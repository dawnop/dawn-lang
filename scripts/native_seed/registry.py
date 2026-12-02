"""Collect immutable qualification job evidence from a successor job."""

from contextlib import contextmanager
import json
from pathlib import Path
import re
import signal
import time

from native_seed import contract as c

TIMEOUT_SECONDS = 300
POLL_SECONDS = 5


def terminal(job):
    steps = job.get('steps')
    return (job.get('status') == 'completed' and
            isinstance(job.get('conclusion'), str) and bool(job['conclusion']) and
            isinstance(steps, list) and bool(steps) and
            all(isinstance(s, dict) and s.get('status') == 'completed' and
                isinstance(s.get('conclusion'), str) and bool(s['conclusion']) for s in steps) and
            sum(s.get('name') == 'Complete job' for s in steps) == 1)


def require_terminal(job):
    c.require(terminal(job), 'qualification-registry',
              'job and every step must be completed with conclusions, including Complete job')


class RegistryTimeout(c.Rejected):
    pass


@contextmanager
def deadline(seconds):
    """Bound transport retries and Retry-After waits as well as polling sleeps."""
    def expired(*_):
        raise RegistryTimeout('qualification-registry: terminal registry deadline exceeded')
    previous = signal.getsignal(signal.SIGALRM)
    c.require(signal.getitimer(signal.ITIMER_REAL) == (0.0, 0.0),
              'qualification-registry', 'nested registry deadline')
    signal.signal(signal.SIGALRM, expired)
    signal.setitimer(signal.ITIMER_REAL, seconds)
    try:
        yield
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)


def wait_for_jobs(names, fetch, log):
    """Keep each actual snapshot; never repair a partially updated API response."""
    started = time.monotonic()
    attempt = 0
    log = Path(log)
    log.parent.mkdir(parents=True, exist_ok=True)

    def record(state, **fields):
        row = dict(schema=1, kind='native-terminal-registry', state=state, poll=attempt,
                   elapsed_seconds=time.monotonic() - started,
                   timeout_seconds=TIMEOUT_SECONDS, **fields)
        with log.open('a') as stream:
            stream.write(json.dumps(row, sort_keys=True) + '\n')
        summary = {k: v for k, v in row.items() if k != 'jobs'}
        if 'jobs' in row:
            summary['snapshot_sha256'] = c.digest(c.canonical(row['jobs']))
        print('NATIVE_REGISTRY ' + json.dumps(summary, sort_keys=True), flush=True)

    record('started', expected_jobs=names)
    try:
        with deadline(TIMEOUT_SECONDS):
            while True:
                if time.monotonic() - started >= TIMEOUT_SECONDS:
                    raise RegistryTimeout('qualification-registry: terminal registry deadline exceeded')
                attempt += 1
                jobs = fetch()
                selected = []
                for name in names:
                    matches = [j for j in jobs if j['name'] == name or j['name'].endswith(' / ' + name)]
                    c.require(len(matches) <= 1, 'qualification-registry', 'duplicate actual job: ' + name)
                    selected.extend(matches)
                ready = len(selected) == len(names) and all(terminal(j) for j in selected)
                record('terminal' if ready else 'pending', jobs=selected)
                if time.monotonic() - started >= TIMEOUT_SECONDS:
                    raise RegistryTimeout('qualification-registry: terminal registry deadline exceeded')
                if ready:
                    return jobs
                remaining = TIMEOUT_SECONDS - (time.monotonic() - started)
                if remaining <= 0:
                    raise RegistryTimeout('qualification-registry: terminal registry deadline exceeded')
                time.sleep(min(POLL_SECONDS, remaining))
    except RegistryTimeout:
        record('timeout')
        raise
    except Exception:
        record('failed')
        raise


def check_workflows(workflows):
    """Reject self-attestation or a missing needs edge in every qualification route.

    The caller supplies parsed repository workflows. Release qualification uses
    the same local reusable workflow, so it inherits this DAG and terminal gate.
    """
    command = lambda step, verb: re.search(r'native-seed-orchestrate\.py\s+' + verb + r'\b', step.get('run', ''))
    found = False
    for filename, workflow in workflows.items():
        jobs = workflow.get('jobs', {})
        roots = {key for key, job in jobs.items() if any(
            command(s, 'certificate') or re.search(r'native-seed-qualify\.py\s+run\b', s.get('run', ''))
            for s in job.get('steps', []))}
        collectors = {key for key, job in jobs.items() if any(command(s, 'collect') for s in job.get('steps', []))}
        if not roots and not collectors:
            continue
        found = True
        c.require(roots and collectors and not roots & collectors, 'qualification-registry-layout',
                  filename + ': registry collectors must be separate successor jobs')

        def ancestors(key, visiting):
            c.require(key not in visiting and key in jobs, 'qualification-registry-layout', 'invalid needs graph')
            needs = jobs[key].get('needs', [])
            needs = [needs] if isinstance(needs, str) else needs
            c.require(isinstance(needs, list), 'qualification-registry-layout', 'needs must enumerate jobs')
            result = set(needs)
            for parent in needs:
                result.update(ancestors(parent, visiting | {key}))
            return result

        for collector in collectors:
            c.require(roots <= ancestors(collector, set()), 'qualification-registry-layout',
                      filename + ': collector must depend on every described job')
    c.require(found, 'qualification-registry-layout', 'no qualification registry collectors')
    release = workflows['release.yml']['jobs']['qualification']
    c.require(release['uses'] == './.github/workflows/native-seed-qualify.yml' and
              'native-seed-qualify.yml' in workflows, 'qualification-registry-layout',
              'release qualification must use the checked local successor workflow')
