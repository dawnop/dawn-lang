#!/usr/bin/env python3
"""Collect verifiable Actions observations for the manual budget audit.

Read original runs and every attempt separately, retaining the raw run and job
responses and checking page totals against distinct IDs. A fixed --since /
--until window includes running and failed runs and is never cut by --runs.
Use --branch '' to include PRs and other branches. Every attempt uses its own
run_started_at and jobs endpoint; inherited successes are not new execution.

The version 2 report records successful, failed, executed and unexecuted
cancellations, skipped, right censored and invalid clock records separately.
D is job execution, W is budgeted job-seconds, Q is scheduling wait, S is
attempt wall time, and span starts at original run creation. P50/P95/max and
identity groups distinguish first attempts from reruns, event, actual runner
image/version, steps and source input. A source SHA is not a cache or hardware
identity and does not prove the checkout of a PR merge was identical.

StepsAt reads gates.yml and the toolchain action at each run's source SHA.
PlainStepsAt reads other workflows. Both retain the existing steps_lock
semantics, including rename continuity and reshard separation. Unknown images
and invalid times are data quality errors. Raw values are never repaired.
Legacy reports lack the timestamps needed to verify these properties and must
be collected again; --restep only refreshes version 2 reports.

    scripts/gate-observations.py --since 2026-11-03T18:00:00Z \
        --until 2026-11-10T18:00:00Z --out /tmp/ci.json
    scripts/gate-observations.py --selftest
    scripts/check-gate-budgets.py --observed /tmp/ci.json --observed /tmp/tile.json

The compatible per_run view contains attempt 1 only, and a partial run cannot
claim full success. The observed audit recomputes from raw records rather than
trusting derived maxima. This collector needs a token and remains a manual or
scheduled audit; its offline selftest needs neither a token nor a network.
"""

import argparse
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import time
import zipfile
from datetime import datetime, timezone

import repo_env  # scripts/repo_env.py, the reader of scripts/repo.env


# `gh api` against a 5xx or a dropped connection is the server's trouble, not
# an answer: the nightly of 2026-10-07 died on one HTTP 502 for
# runs/37270212284/jobs, a run whose jobs the same call returned a few hours
# later (#610). A refusal that says anything else (404, 403, a bad argument)
# is final and is not repeated.
GH_ATTEMPTS = 3
GH_RETRY_WAIT = 5  # seconds before the second try, doubled for the third
GH_CALL_TIMEOUT = 30  # seconds for one JSON subprocess or default call
GH_TOTAL_TIMEOUT = 60  # seconds for one default _gh operation, including backoff
GH_LOG_CALL_TIMEOUT = 120  # seconds for one release-reader log archive/job download
GH_LOG_TOTAL_TIMEOUT = 375  # 3 * 120 + 5 + 10: three full log download attempts
_TRANSIENT = (
    "HTTP 500", "HTTP 502", "HTTP 503", "HTTP 504", "Server Error",
    "connection reset", "timeout", "timed out", "EOF",
)


def _gh(args, *, binary=False, call_timeout=GH_CALL_TIMEOUT, total_timeout=GH_TOTAL_TIMEOUT):
    """Return stdout or fail within the retry deadline, recording each failure.

    Evidence goes to stderr, retained by the existing nightly output capture.
    Omit response bodies, headers and query values from public diagnostics.
    Proxy variables are inherited from the environment as `gh` documents.
    """
    env = dict(os.environ)
    endpoint = next((arg for arg in args if arg.startswith("repos/")), "[redacted]")
    if "?" in endpoint:
        endpoint = endpoint.split("?", 1)[0] + "?[redacted]"
    deadline = time.monotonic() + total_timeout
    error_class = "deadline_exceeded"
    attempt = 0
    for next_attempt in range(1, GH_ATTEMPTS + 1):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        attempt = next_attempt
        try:
            proc = subprocess.run(
                args, capture_output=True, text=not binary, env=env, check=False,
                timeout=min(call_timeout, remaining),
            )
        except subprocess.TimeoutExpired:
            error_class, transient = "timeout", True
        except OSError:
            error_class, transient = "os_error", False
        else:
            if proc.returncode == 0:
                return proc.stdout
            error = (proc.stderr.decode("utf-8", "replace")
                     if isinstance(proc.stderr, bytes) else proc.stderr)
            status = re.search(r"HTTP (\d{3})\b", error)
            transient = any(t in error for t in _TRANSIENT)
            if status:
                error_class = "http_" + status[1]
                transient = status[1] in ("500", "502", "503", "504")
            else:
                error_class = "transient" if transient else "non_retryable"
        print("gh failure: " + json.dumps({
            "endpoint": endpoint, "attempt": attempt,
            "error_class": error_class, "redacted": True,
        }, sort_keys=True), file=sys.stderr, flush=True)
        if not transient or attempt == GH_ATTEMPTS:
            break
        wait = GH_RETRY_WAIT * 2 ** (attempt - 1)
        if wait >= deadline - time.monotonic():
            break
        time.sleep(wait)
    raise SystemExit(
        f"gh api {endpoint} failed after {attempt} attempt(s): {error_class} "
        f"(retry limit {GH_ATTEMPTS}, total limit {total_timeout}s; details redacted)"
    )


def gh_json(args):
    """Run `gh` and parse its stdout as JSON."""
    return json.loads(_gh(args))


def gh_text(args, *, call_timeout=GH_CALL_TIMEOUT, total_timeout=GH_TOTAL_TIMEOUT):
    """Run `gh` and return its stdout."""
    return _gh(args, call_timeout=call_timeout, total_timeout=total_timeout)


def gh_bytes(args, *, call_timeout=GH_CALL_TIMEOUT, total_timeout=GH_TOTAL_TIMEOUT):
    """Read an attempt's log archive without decoding compressed bytes."""
    return _gh(args, binary=True, call_timeout=call_timeout, total_timeout=total_timeout)


# Spelled from this file rather than as a join on the repository root, for
# the reason check-gate-budgets.py's current_digests gives.
HERE = pathlib.Path(__file__).resolve().parent
GATES_EXTERNAL = (HERE / "gates-external/gatesplan.py").parent


class StepsAt:
    """{job: steps digest} of gates.yml at a commit, read once per content.

    Keyed by the (gates.yml, toolchain action) blob pair, because most
    commits in a week do not touch either and parsing is the only cost that
    grows with the window. `reads` counts what was done, for the report.
    """

    def __init__(self, repo, git_dir=HERE.parent):
        sys.path.insert(0, str(GATES_EXTERNAL))
        import gatesplan
        import steps_lock
        self.gatesplan = gatesplan
        self.steps_lock = steps_lock
        self.repo = repo
        self.git_dir = git_dir
        self.by_blobs = {}
        self.by_commit = {}
        self.reads = {"commits": 0, "parsed": 0, "api": 0, "refused": 0}

    def _git(self, *args):
        proc = subprocess.run(
            ["git", "-C", str(self.git_dir), *args],
            capture_output=True, text=True, check=False,
        )
        return proc.stdout if proc.returncode == 0 else None

    def _texts(self, sha):
        """-> (cache key, gates.yml text, action text) at sha."""
        paths = (self.gatesplan.GATES_PATH, self.gatesplan.TOOLCHAIN_PATH)
        blobs = [self._git("rev-parse", "--verify", "-q", f"{sha}:{path}")
                 for path in paths]
        if all(blobs):
            key = tuple(blob.strip() for blob in blobs)
            if key in self.by_blobs:
                return key, None, None
            texts = [self._git("cat-file", "blob", blob) for blob in key]
            if all(text is not None for text in texts):
                return key, texts[0], texts[1]
        self.reads["api"] += 1
        texts = [
            gh_text([
                "gh", "api", "-H", "Accept: application/vnd.github.raw",
                f"repos/{self.repo}/contents/{path}?ref={sha}",
            ])
            for path in paths
        ]
        return ("commit", sha), texts[0], texts[1]

    def at(self, sha):
        """-> ({job: digest}, None) or (None, why gatesplan refused it)."""
        if sha in self.by_commit:
            return self.by_commit[sha]
        self.reads["commits"] += 1
        key, gates, action = self._texts(sha)
        if key not in self.by_blobs:
            self.reads["parsed"] += 1
            try:
                self.by_blobs[key] = (
                    {**{"plan": self.steps_lock.plain_job_digests(gates)["plan"]},
                     **self.steps_lock.job_digests(gates, action)}, None)
            except self.gatesplan.PlanError as error:
                self.reads["refused"] += 1
                self.by_blobs[key] = (None, str(error))
        self.by_commit[sha] = self.by_blobs[key]
        return self.by_commit[sha]


class PlainStepsAt:
    """{job: steps digest} of one workflow gatesplan does not model, at a commit.

    The same idea as StepsAt for a file with no composite action in it
    (tile.yml): the digest is steps_lock.plain_job_digests of the workflow
    text at the run's commit, read once per distinct blob.
    """

    def __init__(self, repo, workflow, git_dir=HERE.parent):
        sys.path.insert(0, str(GATES_EXTERNAL))
        import steps_lock
        self.steps_lock = steps_lock
        self.repo = repo
        self.path = f".github/workflows/{workflow}"
        self.git_dir = git_dir
        self.by_blob = {}
        self.by_commit = {}
        self.reads = {"commits": 0, "parsed": 0, "api": 0, "refused": 0}

    def _git(self, *args):
        proc = subprocess.run(
            ["git", "-C", str(self.git_dir), *args],
            capture_output=True, text=True, check=False)
        return proc.stdout if proc.returncode == 0 else None

    def at(self, sha):
        """-> ({job: digest}, None) or (None, why the file was refused)."""
        if sha in self.by_commit:
            return self.by_commit[sha]
        self.reads["commits"] += 1
        blob = self._git("rev-parse", "--verify", "-q", f"{sha}:{self.path}")
        text = self._git("cat-file", "blob", blob.strip()) if blob else None
        key = blob.strip() if text is not None else ("commit", sha)
        if key not in self.by_blob:
            if text is None:
                self.reads["api"] += 1
                text = gh_text([
                    "gh", "api", "-H", "Accept: application/vnd.github.raw",
                    f"repos/{self.repo}/contents/{self.path}?ref={sha}"])
            self.reads["parsed"] += 1
            try:
                self.by_blob[key] = (self.steps_lock.plain_job_digests(text), None)
            except Exception as error:  # a file yaml or the shape refuses
                self.reads["refused"] += 1
                self.by_blob[key] = (None, str(error))
        self.by_commit[sha] = self.by_blob[key]
        return self.by_commit[sha]


def steps_reader(repo, workflow):
    """The StepsAt for gates.yml's workflow (ci.yml), PlainStepsAt otherwise."""
    return StepsAt(repo) if workflow == "ci.yml" else PlainStepsAt(repo, workflow)


def attach_steps(per_run, steps_at):
    """Give every per-run record its jobs' steps digests (or the refusal)."""
    for record in per_run:
        digests, error = steps_at.at(record["head_sha"])
        if digests is None:
            record["steps"] = None
            record["steps_error"] = error
        else:
            record["steps"] = {job: digests[job]
                               for job in record["jobs"] if job in digests}


def strip_caller(name):
    """`test / native-diff` -> `native-diff`; a bare name is unchanged."""
    return name.rsplit(" / ", 1)[-1].strip()


def parse_time(stamp):
    return datetime.fromisoformat(stamp.replace("Z", "+00:00"))


def parse_since(text):
    """--since as an instant, or SystemExit naming what it could not read.

    This used to be compared with the API's createdAt as a string, which is
    only right when both are spelled the same way. `2026-9-23` sorts after
    every `2026-09-...` stamp and silently matched nothing (the failure then
    reads "no completed runs matched", as if the runs were missing), and an
    offset like `+08:00` was compared character by character with a `Z`
    stamp, so the window was off by the offset without a word. Now the value
    is parsed: a bare date means midnight UTC, a stamp without an offset is
    UTC, and anything else is refused.
    """
    try:
        when = datetime.fromisoformat(text.strip().replace("Z", "+00:00"))
    except ValueError:
        raise SystemExit(
            f"--since {text!r} is not an ISO 8601 date or timestamp "
            "(for example 2026-09-23 or 2026-09-23T00:00:00Z)"
        )
    if when.tzinfo is None:
        when = when.replace(tzinfo=timezone.utc)
    return when


def read_pages(repo, endpoint, field, fetch=None):
    """Retain every response and verify total_count against distinct IDs."""
    from gate_observation_data import read_pages as fetch_pages
    return fetch_pages(repo, endpoint, field, fetch or gh_json)


def collect(repo, branch, workflow, runs, since, allow_empty=False, until=None,
            *, steps_at=None, archive_reader=None, log_jobs=None, event=None, log_budget=None):
    """Read original runs, then every attempt's own detail and paged jobs."""
    from gate_observation_data import rebuild, classify, headers_from_archive
    log_kwargs = ({} if log_budget is None
                  else {"call_timeout": log_budget[0], "total_timeout": log_budget[1]})
    until = until or datetime.now(timezone.utc)
    # The API query spells a literal Z. Convert before formatting it, or an
    # offset-bearing bound silently enumerates a different creation window.
    since = since.astimezone(timezone.utc) if since is not None else None
    until = until.astimezone(timezone.utc)
    query = "created=" + (since.strftime("%Y-%m-%dT%H:%M:%SZ") if since else "*")
    query += ".." + until.strftime("%Y-%m-%dT%H:%M:%SZ")
    if branch:
        query += f"&branch={branch}"
    if event:
        query += f"&event={event}"
    pages = read_pages(repo, f"actions/workflows/{workflow}/runs?{query}", "workflow_runs")
    listed = [run for page in pages for run in page["workflow_runs"]]
    listed.sort(key=lambda r: parse_time(r["created_at"]), reverse=True)
    # A fixed window is complete, even when it contains more than --runs.
    picked = listed if since else listed[:runs]
    if not picked and not allow_empty:
        raise SystemExit(f"no {workflow} runs matched the observation window")
    steps_at = steps_at or steps_reader(repo, workflow)
    raw = []
    image_reads = {"attempt_archives": 0, "job_fallbacks": 0}
    for original in picked:
        rid = original["id"]
        for attempt in range(1, original.get("run_attempt", 1) + 1):
            endpoint = f"actions/runs/{rid}/attempts/{attempt}"
            run = gh_json(["gh", "api", f"repos/{repo}/{endpoint}"])
            jobs_pages = read_pages(repo, endpoint + "/jobs?", "jobs")
            steps, steps_error = steps_at.at(run["head_sha"])
            expected = sorted(set(steps or {}) | ({"plan"} if workflow == "ci.yml" else set()))
            logs = {}
            jobs = [job for page in jobs_pages for job in page["jobs"]]
            fresh = {job["id"] for job in jobs if classify(
                job, run, until.timestamp(), set())[0] in
                ("success", "failure", "cancelled_executed")}
            if log_jobs is not None and not log_jobs(jobs):
                fresh = set()
            headers, archive_sha, archive_error = {}, None, None
            extra = {}
            if fresh:
                image_reads["attempt_archives"] += 1
                try:
                    payload = gh_bytes([
                        "gh", "api", "--allow-escape-sequences",
                        f"repos/{repo}/{endpoint}/logs"], **log_kwargs)
                    headers = headers_from_archive(payload)
                    archive_sha = hashlib.sha256(payload).hexdigest()
                    if archive_reader is not None:
                        extra = archive_reader(payload, jobs)
                except (SystemExit, zipfile.BadZipFile, ValueError) as error:
                    archive_error = str(error)
            for page in jobs_pages:
                for job in page["jobs"]:
                    if job["name"] in headers:
                        logs[str(job["id"])] = headers[job["name"]]
                        continue
                    if job["id"] not in fresh:
                        continue
                    image_reads["job_fallbacks"] += 1
                    try:
                        # The image identity is at the start of this raw log.
                        logs[str(job["id"])] = gh_text([
                            "gh", "api", "--allow-escape-sequences",
                            f"repos/{repo}/actions/jobs/{job['id']}/logs"], **log_kwargs)[:16384]
                    except SystemExit:
                        logs[str(job["id"])] = ""
            if extra.get("native_observation"):
                steps = extra["native_observation"]["job_steps"]
                expected = sorted(steps)
                steps_error = None
            raw.append({"run": run, "jobs_pages": jobs_pages, "steps": steps,
                        "steps_error": steps_error, "expected_jobs": expected,
                        "input": run["head_sha"], "image_logs": logs,
                        "image_archive_sha256": archive_sha,
                        "image_archive_error": archive_error, **extra})
    report = {"schema": 2, "generated": datetime.now(timezone.utc).isoformat(),
              "repo": repo, "branch": branch, "workflow": workflow,
              "event_filter": event,
              "since": since.isoformat() if since else None, "until": until.isoformat(),
              "raw_run_pages": pages, "selected_run_ids": [r["id"] for r in picked],
              "raw_attempts": raw, "runs": [r["id"] for r in picked],
              "oldest_run_created": picked[-1]["created_at"] if picked else None,
              "newest_run_created": picked[0]["created_at"] if picked else None,
              "steps_reads": steps_at.reads, "image_reads": image_reads}
    return rebuild(report)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--repo", default=repo_env.github_repo())
    ap.add_argument("--branch", default="main", help="empty string reads all branches")
    ap.add_argument("--workflow", default="ci.yml")
    ap.add_argument("--runs", type=int, default=25,
                    help="sample limit without --since; a fixed window is never truncated")
    ap.add_argument("--since", help="start of the complete creation window (ISO timestamp)")
    ap.add_argument("--until", help="fixed observation cutoff (ISO timestamp)")
    ap.add_argument("--out", type=pathlib.Path)
    ap.add_argument("--allow-empty", action="store_true")
    ap.add_argument("--restep", type=pathlib.Path)
    ap.add_argument("--quality-warnings", action="store_true",
                    help="report data quality errors as warnings and exit 0 on them "
                         "(the nightly report, which must not fail on a one-off API "
                         "clock anomaly); the default keeps them an error")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    if args.selftest:
        import gate_observation_test
        return gate_observation_test.selftest()
    if args.out is None:
        ap.error("--out is required")
    from gate_observation_data import rebuild, summary_lines
    if args.restep:
        report = json.loads(args.restep.read_text(encoding="utf-8"))
        if report.get("schema") != 2:
            raise SystemExit("legacy reports lack raw timestamps; regenerate instead of --restep")
        reader = steps_reader(report["repo"], report["workflow"])
        for entry in report["raw_attempts"]:
            entry["steps"], entry["steps_error"] = reader.at(entry["run"]["head_sha"])
            entry["expected_jobs"] = sorted(set(entry["steps"] or {}) |
                                            ({"plan"} if report["workflow"] == "ci.yml" else set()))
        report = rebuild(report)
    else:
        report = collect(args.repo, args.branch, args.workflow, args.runs,
                         parse_since(args.since) if args.since else None,
                         args.allow_empty, parse_since(args.until) if args.until else None)
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"wrote {args.out}: {len(report['runs'])} original runs, "
          f"{len(report['attempts'])} attempts; pagination counts verified")
    print(f"image reads: {report.get('image_reads', 'not recorded')}")
    for line in summary_lines(report):
        print(line)
    return quality_status(report["data_quality_errors"], args.quality_warnings)


def quality_status(errors, as_warnings):
    """Print the data quality errors and return the exit status they earn:
    1 by default, 0 when they are only warnings (--quality-warnings), in which
    case the count is printed so a report still shows how much was set aside."""
    label = "warning: data quality" if as_warnings else "data quality error"
    for issue in errors:
        print(f"{label}: {issue}", file=sys.stderr)
    if as_warnings and errors:
        print(f"warning: {len(errors)} data quality error(s) set aside; "
              "their records are not counted in the observations")
    return int(bool(errors) and not as_warnings)


if __name__ == "__main__":
    sys.exit(main())
