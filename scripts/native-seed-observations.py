#!/usr/bin/env python3
"""Read Actions history into an attribution ledger and a seven-sample-day verdict.

Only GET requests are used. Keep the raw enumeration next to the result so a
reviewer can reproduce it without trusting cached totals. Output belongs outside
source checkouts; a reader must not change the repository it is judging.
"""
import argparse
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import sys
import tempfile
import zipfile

# A diagnostic read must not refresh bytecode caches inside the checkout.
sys.dont_write_bytecode = True

from gate_observation_data import pages_check, rebuild
from native_seed.observation import readiness
import repo_env

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('actions_collector', HERE / 'gate-observations.py')
collector = importlib.util.module_from_spec(spec)
spec.loader.exec_module(collector)


class ActionsOnlySteps:
    # The checked-out producer reports the expected digests in its Actions log.
    # Historical runs without that record remain unknown. Never fetch contents,
    # tags or local Git state to manufacture a missing production observation.
    reads = {'actions_only': True}

    def at(self, sha):
        return None, 'no native push observation at this source'


def archive_records(payload, jobs):
    markers, failure_logs, modes = {}, {}, set()
    documents, folders, step_logs = [], {}, {}
    with zipfile.ZipFile(io.BytesIO(payload)) as archive:
        for member in archive.infolist():
            if member.is_dir():
                continue
            text = archive.read(member).decode('utf-8-sig', 'replace')
            documents.append((member.filename, text))
            for match in re.finditer(r'NATIVE_PUSH_OBSERVATION (\{[^\r\n]+\})', text):
                value = json.loads(match[1])
                markers[json.dumps(value, sort_keys=True)] = value
            modes.update(re.findall(r'\bMODE: (pairs|initial|promotion|mechanism)\b', text))
            named = re.search(r'Complete job name:\s*([^\r\n]+)', text)
            if named:
                for job in jobs:
                    if named[1].strip() == job['name'] and job.get('conclusion') == 'failure':
                        failure_logs[str(job['id'])] = text
                        parent = str(PurePosixPath(member.filename).parent)
                        if parent != '.':
                            folders[parent] = str(job['id'])
    # Legacy archives carry separate setup and failing-step files inside a job
    # folder; current archives hold a top-level combined job log plus
    # `<job>/system.txt` with no per-step files, so failed-step segments are
    # derived at read time inside observation.py. Bind legacy folders using the
    # setup header, never infer a job identity from a sanitized filename.
    for name, text in documents:
        job_id = folders.get(str(PurePosixPath(name).parent))
        if job_id is not None:
            failure_logs[job_id] += '\n' + text
            number = re.match(r'(\d+)_', PurePosixPath(name).name)
            if number:
                failed = [s for j in jobs if str(j['id']) == job_id for s in j.get('steps', [])
                          if s.get('number') == int(number[1]) and
                          s.get('conclusion') in ('failure', 'timed_out', 'action_required')]
                if len(failed) == 1:
                    key = str(int(number[1]))
                    target = step_logs.setdefault(job_id, {})
                    if key in target:
                        raise ValueError('duplicate failed-step log in the Actions archive')
                    target[key] = {'text': text, 'sha256': hashlib.sha256(text.encode()).hexdigest()}
    if len(markers) > 1:
        raise ValueError('multiple native observation records in one attempt')
    return dict(native_observation=next(iter(markers.values()), None),
                failure_logs=failure_logs, failure_step_logs=step_logs, qualification_modes=sorted(modes))


def pair_audit(reports):
    if {p['workflow'] for p in reports} != {'release.yml', 'native-seed-qualify.yml'} or len(reports) != 2:
        raise ValueError('both complete qualification workflow enumerations are required')
    failures, unknown, ledger = [], [], []
    for raw in reports:
        rebuilt = rebuild(raw)
        for entry in rebuilt['raw_attempts']:
            run = entry['run']
            jobs, _ = pages_check(entry['jobs_pages'], 'jobs')
            modes = entry.get('qualification_modes', [])
            formal = 'pairs' in modes or any('qualify group 2 root' in j['name'] for j in jobs)
            relevant = formal or any('qualify group ' in j['name'] for j in jobs)
            if not relevant and raw['workflow'] == 'release.yml':
                continue
            state = 'unclassified'
            if formal and any(j.get('conclusion') in ('failure', 'timed_out') for j in jobs):
                state = 'pair_failure'
                failures.append([run['id'], run['run_attempt']])
            elif formal and (run.get('status') != 'completed' or run.get('conclusion') != 'success'):
                state = 'incomplete_pair'
                unknown.append([run['id'], run['run_attempt']])
            elif run.get('conclusion') != 'success':
                unknown.append([run['id'], run['run_attempt'], 'qualification_failure_needs_attribution'])
            else:
                state = 'formal_success' if formal else 'nonformal'
            ledger.append({'run': run['id'], 'attempt': run['run_attempt'], 'formal': formal,
                           'state': state, 'modes': modes, 'jobs': jobs})
    return {'complete': True, 'failures': failures, 'unknown': unknown, 'ledger': ledger}


def output_path(path):
    path = path.resolve()
    for parent in [path.parent, *path.parent.parents]:
        if (parent / '.git').exists():
            raise ValueError('observation output must be outside every source checkout')
    path.parent.mkdir(parents=True, exist_ok=True)
    return path


def write_output(path, value):
    # Replacing the directory entry avoids following a pre-existing hard link
    # into a checkout, while keeping a failed collection from leaving half JSON.
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=path.parent, delete=False) as stream:
            temporary = Path(stream.name)
            json.dump(value, stream, indent=2)
            stream.write('\n')
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', default=repo_env.github_repo())
    parser.add_argument('--since', help='F1 creation-window start, UTC ISO timestamp; never a run-count limit')
    parser.add_argument('--until', help='fixed cutoff, UTC ISO timestamp')
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--replay', type=Path, help='recompute a retained raw Actions collection without network')
    parser.add_argument('--reviews', type=Path, help='external step-bound attribution reviews')
    args = parser.parse_args()
    destination = output_path(args.out)
    if args.replay:
        raw = json.loads(args.replay.read_text())
    else:
        if not args.since or not args.until:
            parser.error('--since and --until are required for a complete fixed window')
        since, until = collector.parse_since(args.since), collector.parse_since(args.until)
        if since >= until:
            parser.error('the observation window must have positive length')
        def collect(workflow, branch):
            # A legacy run with no real native job cannot become a final sample.
            # Keep its images explicitly unknown instead of downloading dozens
            # of unrelated job logs. Pair accounting uses raw job conclusions;
            # its qualification certificates retain their own image evidence.
            def needs_logs(jobs):
                return workflow == 'ci.yml' and any(
                    j['name'].rsplit(' / ', 1)[-1] == 'native-seed-push' for j in jobs)
            return collector.collect(args.repo, branch, workflow, 0, since, True, until,
                                     steps_at=ActionsOnlySteps(), archive_reader=archive_records,
                                     log_jobs=needs_logs, event='push' if workflow == 'ci.yml' else None,
                                     log_budget=(collector.GH_LOG_CALL_TIMEOUT, collector.GH_LOG_TOTAL_TIMEOUT))
        raw = collect('ci.yml', 'main')
        raw['pair_reports'] = [collect(w, '') for w in ('release.yml', 'native-seed-qualify.yml')]
        write_output(destination.with_suffix('.raw.json'), raw)
    for paired in raw.get('pair_reports', []):
        if (paired['since'], paired['until'], paired['repo']) != (raw['since'], raw['until'], raw['repo']):
            raise ValueError('pair enumeration differs from the push observation window')
    reviews = json.loads(args.reviews.read_text()) if args.reviews else []
    result = readiness(raw, reviews=reviews, pair_audit=pair_audit(raw.get('pair_reports', [])))
    write_output(destination, result)
    keys = ('observation_ready', 'sample_days', 'successful_main_pushes', 'native_attributed_failures',
            'current_window_start', 'requires_ruling', 'classifications')
    print(json.dumps({k: result[k] for k in keys}, sort_keys=True))
    # A completed read is distinct from a release verdict. Callers wanting a
    # gate must inspect observation_ready, not infer authorization from exit 0.
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, zipfile.BadZipFile) as exc:
        print('REJECT observation: ' + str(exc), file=sys.stderr)
        sys.exit(1)
