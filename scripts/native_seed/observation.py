"""Rebuild a release observation ledger from complete, retained Actions data.

Green runs alone cannot prove zero failures. Enumeration and each attempt are
checked before attribution, and unknowns are deliberately not the number zero.
Windows are chronological segments; returning to an old shape never joins them.
"""
from collections import Counter
from datetime import datetime, timedelta, timezone
import hashlib
import json
import re

from gate_observation_data import rebuild, pages_check, job_name, instant

WATCHED = {
    'native-seed-push': ('actual locked native launch and selector controls',),
    'tree-policy': ('native seed light structure and fixture controls',),
    'java-target-classpath': ('bootstrap guards (cache generation, seed verification)',
                              'native seed transition and builder receipt controls',
                              'native seed event base and evidence tier controls'),
    'prev-diff-native': ('the native release artifact',),
    'prev-diff-native-2': ('the native release artifact',),
}


STAMP = r'(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z) '
HEADER = re.compile('^' + STAMP + r'##\[group\]Run (.*)$')
OPEN_ACTION = re.compile('^' + STAMP + r'##\[start-action ')
CLOSE_ACTION = re.compile('^' + STAMP + r'##\[end-action ')
TAIL = re.compile('^' + STAMP + r'(Post job cleanup\.|Cleaning up orphan processes)$')
SYNTHETIC = ('Set up job', 'Complete job')


def step_segments(text, steps):
    """Derive {step_number: (segment_text, [start_line, end_line])} from a combined job log.

    Returns None unless action brackets balance, no top-level header follows the
    post/cleanup tail, header count and order match the API's executed main
    steps, every header timestamp fits its step bounds, and unnamed `Run ...`
    step labels match verbatim.
    """
    lines = text.split('\n')
    heads, depth, tail = [], 0, None
    for index, line in enumerate(lines):
        if OPEN_ACTION.match(line):
            depth += 1
        elif CLOSE_ACTION.match(line):
            if depth == 0:
                return None
            depth -= 1
        elif depth == 0:
            head = HEADER.match(line)
            if head:
                if tail is not None:
                    return None
                heads.append((index, head[1], head[2]))
            elif heads and tail is None and TAIL.match(line):
                tail = index
    if depth:
        return None
    main = [s for s in steps if s['name'] not in SYNTHETIC and not s['name'].startswith('Post ')
            and s.get('conclusion') not in ('skipped', None)]
    if len(main) != len(heads) or [s['number'] for s in main] != sorted(s['number'] for s in main):
        return None
    bounds = [h[0] for h in heads] + [tail if tail is not None else len(lines)]
    out = {}
    for k, (step, (index, stamp, label)) in enumerate(zip(main, heads)):
        started, completed = step.get('started_at'), step.get('completed_at')
        if not started or not completed:
            return None
        at = datetime.fromisoformat(stamp[:19] + '+00:00')
        start = datetime.fromisoformat(started.replace('Z', '+00:00'))
        end = datetime.fromisoformat(completed.replace('Z', '+00:00'))
        if not start - timedelta(seconds=1) <= at <= end + timedelta(seconds=2):
            return None
        if step['name'].startswith('Run ') and step['name'][4:] != label:
            return None
        stop = bounds[k + 1]
        out[str(step['number'])] = ('\n'.join(lines[index:stop]), [index + 1, stop])
    return out


def compatible(partial, full, unstarted):
    """True when partial matches full everywhere except unstarted empty jobs."""
    if {k: v for k, v in partial.items() if k != 'actual_steps'} != {k: v for k, v in full.items() if k != 'actual_steps'}:
        return False
    a, b = partial['actual_steps'], full['actual_steps']
    return set(a) == set(b) and all(a[n] == b[n] or (n in unstarted and not a[n]) for n in a)


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def day(stamp):
    return datetime.fromtimestamp(instant(stamp), timezone.utc).date().isoformat()


def identity(record, jobs, observations):
    if (record.get('lock_state') != 'qualified' or record.get('selection') != 'default' or
            record.get('controls') != ['invalid-selector-refused', 'native-jar-seed-conflict-refused']):
        raise ValueError('a real qualified default lock and executed selector controls are required')
    required = ('compilation_sha256', 'seed_sha256', 'selector_sha256', 'recipe_sha256',
                'lock_sha256', 'B_sha256')
    for key in required:
        value = record.get(key, '')
        if len(value) != 64 or any(c not in '0123456789abcdef' for c in value):
            raise ValueError('missing native identity: ' + key)
    native_image = next((r['image'] for r in observations if r['name'] == 'native-seed-push'), None)
    if native_image is None:
        raise ValueError('missing native job in the actual Actions response')
    if (record.get('image', {}).get('ImageVersion') != native_image['version'] or
            record.get('image', {}).get('ImageOS') in (None, '', 'unknown')):
        raise ValueError('native environment and actual Actions image disagree')
    prepare = record['preparation']
    if (prepare['cold_builds'] != 1 or prepare['stages'] != ['A', 'B'] or
            prepare['cache'] != 'empty' or prepare['seed_fetch'] != 'locked-release' or
            prepare['pair'] != 'git' or not 0 <= record['preparation_seconds'] <= prepare['budget_seconds']):
        raise ValueError('native preparation differs from the registered single cold build')
    return {'compilation': record['compilation_sha256'], 'seed': record['seed_sha256'],
            'recipe': record['recipe_sha256'], 'lock': record['lock_sha256'],
            'job_steps': record['job_steps'], 'selector_lock': record['selector_sha256'],
            'preparation': prepare,
            'actual_steps': {job_name(j): [(s.get('number'), s['name']) for s in j.get('steps', [])]
                             for j in jobs}}


def readiness(raw, *, reviews=None, pair_audit=None):
    report = rebuild(raw)
    if report.get('workflow') != 'ci.yml' or report.get('branch') != 'main' or not report.get('since'):
        raise ValueError('a complete fixed ci.yml main creation window is required')
    if any(datetime.fromisoformat(report[k].replace('Z', '+00:00')).utcoffset().total_seconds() != 0
           for k in ('since', 'until')):
        raise ValueError('regenerate legacy offset-bound collections with UTC API query bounds')
    originals, _ = pages_check(report['raw_run_pages'], 'workflow_runs')
    if any(r['event'] != 'push' or r['head_branch'] != 'main'
           for r in [*originals, *(entry['run'] for entry in report['raw_attempts'])]):
        raise ValueError('the observation enumeration must contain only main push runs')
    reviews = reviews or []
    reviewed = {}
    for review in reviews:
        key = tuple(review[k] for k in ('run', 'attempt', 'job', 'step'))
        if key in reviewed or review['classification'] not in ('native_failure', 'non_native_failure'):
            raise ValueError('duplicate or unknown attribution review')
        if not review.get('reason') or not review.get('evidence'):
            raise ValueError('an attribution requires a reason and a literal log excerpt')
        reviewed[key] = review
    used_reviews = set()
    observations = {(a['id'], a['attempt']): a for a in report['attempts']}
    records = {}
    for row in report['records']:
        records.setdefault((row['run'], row['attempt']), []).append(row)
    ledger, windows, native_failures, unresolved, equivalence = [], [], [], [], {}
    current, current_shape = None, None
    for entry in sorted(report['raw_attempts'], key=lambda e: (instant(e['run']['created_at']),
                                                              e['run']['id'], e['run']['run_attempt'])):
        run = entry['run']
        rid, attempt = run['id'], run['run_attempt']
        jobs, _ = pages_check(entry['jobs_pages'], 'jobs')
        rows = records.get((rid, attempt), [])
        summary = observations[rid, attempt]
        reasons, failed_steps, verdicts = [], [], []
        marker = entry.get('native_observation')
        key, shape = None, None
        if marker:
            inherited = (str(marker.get('run_attempt')) != str(attempt) and
                         any(r['name'] == 'native-seed-push' and r['classification'] == 'inherited' for r in rows) and
                         str(marker.get('run_id')) == str(rid) and marker.get('source_commit') == run['head_sha'])
            if inherited:
                marker = None
                reasons.append('inherited_native_record_is_not_new_execution')
        if marker:
            if (marker.get('schema') != 1 or marker.get('kind') != 'native-push-observation' or
                    marker.get('source_commit') != run['head_sha'] or
                    str(marker.get('run_id')) != str(rid) or str(marker.get('run_attempt')) != str(attempt)):
                raise ValueError('native observation belongs to another run/attempt/source')
            if marker.get('job_steps') != entry.get('steps'):
                raise ValueError('native observation and expected steps disagree')
            if marker['state'] == 'native_failure':
                verdicts.append('native_failure')
            if marker['state'] == 'success' and marker.get('eligible') is True and marker.get('calibration') is False:
                try:
                    shape = identity(marker, jobs, rows)
                    key = digest(shape)
                except (ValueError, KeyError, TypeError) as exc:
                    reasons.append(str(exc))
            else:
                reasons.append(marker['state'])
        else:
            reasons.append('missing_real_lock_observation')
        for job in jobs:
            for step in job.get('steps', []):
                if step.get('conclusion') not in ('failure', 'timed_out', 'action_required'):
                    continue
                review_key = (rid, attempt, job['id'], step.get('number'))
                step_log = entry.get('failure_step_logs', {}).get(str(job['id']), {}).get(str(step.get('number')))
                if step_log is None and str(job['id']) in entry.get('failure_logs', {}):
                    segments = step_segments(entry['failure_logs'][str(job['id'])], job.get('steps', [])) or {}
                    derived = segments.get(str(step.get('number')))
                    if derived is not None and '##[error]' in derived[0]:
                        text, span = derived
                        step_log = {'text': text, 'sha256': hashlib.sha256(text.encode()).hexdigest(),
                                    'source': 'job-log-segment', 'lines': span}
                evidence = {'run': rid, 'attempt': attempt, 'job': job['id'], 'step': step.get('number'),
                            'job_name': job['name'], 'step_name': step['name'],
                            'step_sha256': digest(step), 'archive_sha256': entry.get('image_archive_sha256'),
                            'step_log_sha256': step_log['sha256'] if step_log else None,
                            'step_log_source': (step_log.get('source', 'archive-step-file') if step_log else None),
                            'step_log_lines': step_log.get('lines') if step_log else None}
                review = reviewed.get(review_key)
                if review:
                    if (review.get('step_sha256') != evidence['step_sha256'] or
                            not evidence['archive_sha256'] or review.get('archive_sha256') != evidence['archive_sha256'] or
                            not step_log or review.get('step_log_sha256') != step_log['sha256'] or
                            hashlib.sha256(step_log['text'].encode()).hexdigest() != step_log['sha256'] or
                            review['evidence'] not in step_log['text']):
                        raise ValueError('attribution is not bound to the actual failed step and log')
                    used_reviews.add(review_key)
                    verdicts.append(review['classification'])
                    evidence['review'] = review
                elif 'native_failure' in verdicts and job_name(job) == 'native-seed-push':
                    evidence['review'] = {'classification': 'native_failure', 'reason': 'real native path refused'}
                else:
                    verdicts.append('unknown')
                failed_steps.append(evidence)
        states = Counter(r['classification'] for r in rows)
        cancelled = run.get('conclusion') == 'cancelled' or any(k.startswith('cancelled') for k in states)
        quality = any(r['errors'] or 'unknown' in r['image'].values() for r in rows
                      if r['classification'] not in ('skipped', 'cancelled_unexecuted', 'inherited'))
        expected = set(entry.get('expected_jobs') or [])
        actual = [job_name(j) for j in jobs]
        complete_jobs = bool(expected) and set(actual) == expected and len(actual) == len(set(actual))
        fully_executed = (complete_jobs and all(r['classification'] == 'success' for r in rows)
                          and run.get('status') == 'completed' and run.get('conclusion') == 'success')
        missing_controls = []
        if fully_executed and marker and marker.get('state') == 'success':
            for name, wanted in WATCHED.items():
                matched = [j for j in jobs if job_name(j) == name]
                for step_name in wanted:
                    executed = [s for j in matched for s in j.get('steps', []) if s['name'] == step_name]
                    if len(executed) != 1 or executed[0].get('conclusion') != 'success':
                        missing_controls.append(name + ': ' + step_name)
        if missing_controls:
            reasons.append('missing_or_skipped_controls: ' + ', '.join(missing_controls))
            quality = True
        successful_rerun = (attempt > 1 and complete_jobs and not quality and run.get('conclusion') == 'success' and
                            all(r['classification'] in ('success', 'inherited') for r in rows))
        if not complete_jobs:
            reasons.append('unknown_or_missing_job_set')
        if quality:
            reasons.append('unknown_image_or_invalid_clock')
        if any(r['classification'] == 'right_censored' for r in rows):
            reasons.append('incomplete_attempt')
        if 'native_failure' in verdicts:
            classification = 'native_failure'
            native_failures.append([rid, attempt])
        elif cancelled:
            classification = 'cancelled'
        elif successful_rerun and not failed_steps:
            classification = 'success'
        elif ('unknown' in verdicts or quality or not complete_jobs or
              (not fully_executed and not (failed_steps and verdicts == ['non_native_failure'] * len(verdicts)))):
            classification = 'unknown'
        elif failed_steps:
            classification = 'non_native_failure'
        elif key is None:
            classification = 'unknown'
        else:
            classification = 'success'
        # Cancellation is not a green native observation, even if some jobs succeeded.
        if (classification == 'unknown' or (cancelled and ('unknown' in verdicts or quality))) and run['event'] == 'push':
            unresolved.append([rid, attempt])
        eligible = (classification == 'success' and fully_executed and attempt == 1 and
                    run['event'] == 'push' and run['head_branch'] == 'main' and key is not None)
        row = {'run': rid, 'original_run': rid, 'attempt': attempt, 'sha': run['head_sha'],
               'event': run['event'], 'branch': run['head_branch'], 'utc_day': day(run['created_at']),
               'workflow_status': run.get('status'), 'workflow_conclusion': run.get('conclusion'),
               'created_at': run['created_at'], 'classification': classification, 'eligible': eligible,
               'reasons': reasons, 'shape_sha256': key, 'shape': shape, 'native': marker,
               'jobs': rows, 'failed_steps': failed_steps, 'D': {r['name']: r['D'] for r in rows},
               'step_results': {job_name(j): j.get('steps', []) for j in jobs},
               'W': summary['W'], 'executed_W': summary['executed_W'], 'S': summary['S'],
               'Q': {r['name']: r['Q'] for r in rows},
               'url': f'https://github.com/{raw["repo"]}/actions/runs/{rid}/attempts/{attempt}'}
        ledger.append(row)
        if shape:
            eq = (marker['compilation_source_sha256'], marker['seed_sha256'], marker['recipe_sha256'])
            previous = equivalence.setdefault(eq, marker['B_sha256'])
            if previous != marker['B_sha256']:
                native_failures.append([rid, attempt, 'same_recipe_different_B'])
                row['classification'] = 'native_failure'
                row['eligible'] = eligible = False
        if run['event'] != 'push' or attempt != 1:
            continue
        # Unknown shape cannot bridge two separated valid segments. Cancellation
        # alone pauses counting, as it does not prove an execution shape changed.
        if key is None:
            if not cancelled:
                current, current_shape = None, None
            continue
        unstarted = {job_name(j) for j in jobs
                     if not j.get('steps') and j.get('conclusion') in ('cancelled', 'skipped')}
        if unstarted and (current is None or current['shape_sha256'] != key):
            # A job that never started reports no steps; its declared steps stay
            # bound by job_steps. Such partial evidence may pause a window, never
            # open or extend one; any started job or native field that differs
            # still starts a new segment.
            if current is None:
                reasons.append('partial_execution_without_window')
                continue
            if compatible(shape, current_shape, unstarted):
                reasons.append('partial_execution_compatible_with_window')
                continue
        if current is None or current['shape_sha256'] != key:
            current = {'start': run['created_at'], 'shape_sha256': key, 'runs': [], 'sample_days': []}
            current_shape = shape
            windows.append(current)
        if eligible:
            current['runs'].append(rid)
            current['sample_days'] = sorted(set(current['sample_days']) | {row['utc_day']})
    if set(reviewed) != used_reviews:
        raise ValueError('unused attribution reviews cannot silently approve another history')
    pair_audit = pair_audit or {'complete': False, 'failures': [], 'unknown': ['not_collected']}
    pair_unknown = pair_audit['unknown'] or ([] if pair_audit['complete'] else ['incomplete_pair_audit'])
    days = len(current['sample_days']) if current else 0
    pushes = len(set(current['runs'])) if current else 0
    requires_ruling = bool(native_failures or pair_audit['failures'])
    signed_zero = len({tuple(r[:2]) for r in native_failures}) if not unresolved and not pair_unknown else None
    ready = days >= 7 and pushes >= 10 and signed_zero == 0 and not requires_ruling
    daily = []
    for utc_day in sorted({r['utc_day'] for r in ledger}):
        entries = [r for r in ledger if r['utc_day'] == utc_day]
        daily.append({'day': utc_day, 'successful_original_pushes': len({r['run'] for r in entries if r['eligible']}),
                      'attempt_classifications': dict(Counter(r['classification'] for r in entries))})
    return {'schema': 1, 'kind': 'native-push-readiness', 'production_authorized': False,
            'observation_ready': ready, 'at_least_7_sample_days': days >= 7,
            'at_least_10_successful_main_pushes': pushes >= 10,
            'native_attributed_failures': signed_zero, 'known_native_failures': native_failures,
            'native_attribution_zero': None if signed_zero is None else signed_zero == 0,
            'requires_ruling': requires_ruling, 'current_window_start': current['start'] if current else None,
            'sample_days': days, 'successful_main_pushes': pushes, 'windows': windows,
            'unresolved_attempts': unresolved, 'classifications': dict(Counter(r['classification'] for r in ledger)),
            'ledger': ledger, 'utc_days': daily, 'pair_audit': pair_audit, 'since': raw['since'], 'until': raw['until']}
