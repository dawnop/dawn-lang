"""Offline controls for the Actions observation reader; no token or network."""

from contextlib import redirect_stderr
from copy import deepcopy
from datetime import datetime, timedelta, timezone
import importlib.util
import io
import json
from pathlib import Path
import sys
import tempfile
from unittest.mock import patch
import zipfile

from gate_observation_data import grouped, headers_from_archive, image_from_log, read_pages, rebuild, stats


def stamp(seconds):
    return (datetime(2026, 11, 1, tzinfo=timezone.utc) +
            timedelta(seconds=seconds)).isoformat()


def job(number=1, start=10, end=110, conclusion="success", name=None):
    return {"id": number, "run_id": 1, "run_attempt": 1,
            "name": name or f"gate-{number}", "created_at": stamp(0),
            "started_at": stamp(start), "completed_at": stamp(end),
            "status": "completed", "conclusion": conclusion,
            "steps": [{"name": "Set up job", "started_at": stamp(start),
                       "completed_at": stamp(start + 1), "conclusion": "success"},
                      {"name": "Complete job", "started_at": stamp(end - 3),
                       "completed_at": stamp(end - 2), "conclusion": conclusion}]}


def fixture(jobs=None):
    jobs = jobs if jobs is not None else [job()]
    run = {"id": 1, "run_attempt": 1, "created_at": stamp(0),
           "run_started_at": stamp(0), "event": "push", "head_branch": "main",
           "head_sha": "source-a", "conclusion": "success"}
    steps = {j["name"]: "steps-" + j["name"] for j in jobs}
    logs = {str(j["id"]): "Image: ubuntu-24.04\nVersion: 20261101.360.1\n" for j in jobs}
    entry = {"run": run, "jobs_pages": [{"total_count": len(jobs), "jobs": jobs}],
             "steps": steps, "expected_jobs": sorted(steps), "input": "source-a",
             "image_logs": logs}
    return {"schema": 2, "workflow": "ci.yml", "until": stamp(100000),
            "raw_run_pages": [{"total_count": 1, "workflow_runs": [deepcopy(run)]}],
            "raw_attempts": [entry]}


def rerun(report, begin):
    entry = deepcopy(report["raw_attempts"][0])
    entry["run"].update(run_attempt=2, run_started_at=stamp(begin),
                        created_at=stamp(begin - 1))
    for page in entry["jobs_pages"]:
        for row in page["jobs"]:
            old = str(row["id"])
            row["id"] += 1000
            row["run_attempt"] = 2
            entry["image_logs"][str(row["id"])] = entry["image_logs"][old]
    report["raw_run_pages"][0]["workflow_runs"][0]["run_attempt"] = 2
    report["raw_attempts"].append(entry)
    return entry


def selftest():
    checks = 0

    def require(condition, label):
        nonlocal checks
        if not condition:
            raise AssertionError(label)
        checks += 1
        print("  verified: " + label)

    clean = rebuild(fixture())
    require(clean["records"][0]["D"] == 100 and clean["attempts"][0]["W"] == 100,
            "valid execution D/W, separate from Q/S")
    require(clean["records"][0]["Q"] == 10 and clean["attempts"][0]["S"] == 110,
            "queue is not charged to job execution")
    before_attempt = fixture()
    before_attempt["raw_attempts"][0]["run"]["run_started_at"] = stamp(1000)
    got = rebuild(before_attempt)
    require(got["records"][0]["errors"] == ["job_before_attempt"] and
            got["attempts"][0]["S"] is None,
            "first attempt cannot bill a job before its own start or produce negative S")
    delayed = fixture()
    delayed["raw_attempts"][0]["run"]["run_started_at"] = stamp(5)
    got = rebuild(delayed)["attempts"][0]
    require(got["S"] == 105 and got["span"] == 110,
            "negative control: original creation and actual attempt dispatch stay separate")

    inherited = fixture([job(i) for i in range(1, 43)])
    rerun(inherited, 1000)
    got = rebuild(inherited)
    require(got["classifications"].get("inherited") == 42 and
            not got["attempts"][1]["jobs"], "42 inherited executions with new IDs are excluded")
    fresh = deepcopy(inherited)
    for row in fresh["raw_attempts"][1]["jobs_pages"][0]["jobs"]:
        row.update(started_at=stamp(1010), completed_at=stamp(1110), created_at=stamp(1000))
        for step in row["steps"]:
            for field in ("started_at", "completed_at"):
                step[field] = (datetime.fromisoformat(step[field]) + timedelta(seconds=1000)).isoformat()
    require(rebuild(fresh)["classifications"].get("success") == 84,
            "negative control: genuinely fresh rerun executions are retained")
    semantic = deepcopy(inherited)
    semantic["raw_attempts"][1]["run"]["run_started_at"] = stamp(0)
    require(rebuild(semantic)["classifications"].get("inherited") == 42,
            "semantic deduplication also catches overlap without earlier starts")

    negative = fixture([job(i) for i in range(1, 21)])
    for row in negative["raw_attempts"][0]["jobs_pages"][0]["jobs"]:
        row["completed_at"] = stamp(1)
    got = rebuild(negative)
    require(got["classifications"].get("data_quality_error") == 20 and not got["jobs"],
            "20 negative successful durations are errors, never zero or absolute values")
    require(rebuild(fixture([job(i) for i in range(1, 21)]))["classifications"]["success"] == 20,
            "negative control: positive successful durations remain observations")

    conflicts = fixture([job(i) for i in range(1, 69)])
    for row in conflicts["raw_attempts"][0]["jobs_pages"][0]["jobs"]:
        row["completed_at"] = stamp(3710)
    got = rebuild(conflicts)
    require(sum("terminal_clock_conflict" in e["errors"] for e in got["data_quality_errors"]) == 68,
            "68 positive durations with stage clock conflicts are isolated")
    require(rebuild(fixture([job(i) for i in range(1, 69)]))["classifications"]["success"] == 68,
            "negative control: aligned job and step clocks remain valid")
    outside = fixture()
    outside["raw_attempts"][0]["jobs_pages"][0]["jobs"][0]["steps"][-1]["completed_at"] = stamp(120)
    require("step_after_job" in rebuild(outside)["data_quality_errors"][0]["errors"],
            "steps outside the job clock bounds are errors")

    overnight = fixture()
    last = rerun(overnight, 84339)
    row = job(1001, start=85000, end=86590)
    row.update(run_attempt=2, created_at=stamp(84339), name="gate-1")
    last["jobs_pages"][0]["jobs"] = [row]
    got = rebuild(overnight)["attempts"][1]
    require(got["S"] == 2251 and got["span"] == 86590,
            "overnight cumulative span 86590 is separate from attempt S 2251")
    require(clean["attempts"][0]["S"] == clean["attempts"][0]["span"],
            "negative control: first attempt without dispatch delay has equal S and span")

    cancelled = job(conclusion="cancelled")
    cancelled["steps"] = []
    got = rebuild(fixture([cancelled]))
    require(got["records"][0]["classification"] == "cancelled_unexecuted" and
            got["records"][0]["D"] is None and not got["attempts"][0]["full"],
            "cancellation without execution is not successful zero seconds")
    # R4 / C12 / C13: unexecuted cancelled job with -1s API placeholder skew vs -3s and executed -1s.
    skewed_unexec = job(start=10, end=9, conclusion="cancelled")
    skewed_unexec["steps"] = []
    got = rebuild(fixture([skewed_unexec]))
    require(got["records"][0]["classification"] == "cancelled_unexecuted" and
            not got["records"][0]["errors"] and not got["data_quality_errors"],
            "unexecuted cancelled job with -1s clock skew stays cancelled_unexecuted")
    beyond_tol = job(start=10, end=7, conclusion="cancelled")
    beyond_tol["steps"] = []
    got = rebuild(fixture([beyond_tol]))
    require(got["records"][0]["classification"] == "data_quality_error" and
            "negative_duration" in got["records"][0]["errors"],
            "negative control: unexecuted cancelled job with -3s skew remains data_quality_error")
    executed_neg = job(start=10, end=9, conclusion="cancelled")
    got = rebuild(fixture([executed_neg]))
    require(got["records"][0]["classification"] == "data_quality_error" and
            "negative_duration" in got["records"][0]["errors"],
            "negative control: executed cancelled job with -1s skew remains data_quality_error")
    require(rebuild(fixture([job(conclusion="cancelled")]))["records"][0]["D"] == 100,
            "negative control: executed cancellation keeps its resource cost")
    failed = rebuild(fixture([job(conclusion="failure")]))
    require(not failed["jobs"] and failed["attempts"][0]["executed_W"] == 100,
            "failure cost is retained outside successful duration distributions")
    clipped = fixture()
    clipped["until"] = stamp(100)
    require(rebuild(clipped)["classifications"] == {"right_censored": 1},
            "completion after cutoff is right censored even if API now says success")
    require(clean["classifications"] == {"success": 1},
            "negative control: completion before cutoff is observed")
    deduped = fixture([job(1, name="dedupe"),
                       job(2, name="tile-golden-1", conclusion="skipped"),
                       job(3, name="tile-shards-complete", conclusion="skipped")])
    deduped["workflow"] = "tile.yml"
    got = rebuild(deduped)["per_run"][0]
    require(got["deduplicated"] and got["conclusion"] == "success" and
            not got["full"] and got["W"] is None and got["executed_W"] == 100,
            "intentional deduplication remains countable without becoming full zero work")
    deduped["raw_attempts"][0]["jobs_pages"][0]["jobs"][1] = job(
        2, name="tile-golden-1", conclusion="cancelled")
    got = rebuild(deduped)["per_run"][0]
    require(not got["deduplicated"] and got["conclusion"] == "incomplete",
            "negative control: cancelled shards cannot masquerade as deduplication")

    broken_pages = fixture()
    broken_pages["raw_attempts"][0]["jobs_pages"][0]["total_count"] = 2
    try:
        rebuild(broken_pages)
    except ValueError:
        require(True, "missing jobs page is refused")
    else:
        require(False, "missing jobs page is refused")
    many = fixture([job(i) for i in range(1, 102)])
    page = many["raw_attempts"][0]["jobs_pages"][0]
    many["raw_attempts"][0]["jobs_pages"] = [
        {"total_count": 101, "jobs": page["jobs"][:100]},
        {"total_count": 101, "jobs": page["jobs"][100:]}]
    require(rebuild(many)["pagination"]["1/1"]["pages"] == 2,
            "negative control: all 101 jobs across two retained pages reconcile")
    missing_attempt = deepcopy(inherited)
    missing_attempt["raw_attempts"].pop()
    try:
        rebuild(missing_attempt)
    except ValueError:
        require(True, "missing attempt is refused even when job counts reconcile")
    else:
        require(False, "missing attempt is refused even when job counts reconcile")
    unknown = fixture()
    unknown["raw_attempts"][0]["image_logs"] = {}
    require(rebuild(unknown)["data_quality_errors"][0]["errors"] == ["unknown_image"],
            "missing image identity is explicit data quality failure")

    require(stats([1, 2, 100, 1000]) == {"n": 4, "p50": 51, "p95": 1000, "max": 1000},
            "P50 is median; P95 is nearest rank")
    require(image_from_log("Version: provisioner\nImage: ubuntu-24.04\nVersion: actual\n")["version"] == "actual",
            "image version is not the provisioner version")
    first = clean["records"][0]
    duplicate = {**first, "run": 2}
    require(len(grouped([first, duplicate], [])) == 1,
            "matching identities share one statistical group")
    for field, value in (("event", "pull_request"), ("steps", "older-shape"),
                         ("input", "source-b"), ("attempt", 2),
                         ("image", {"image": "ubuntu-26.04", "version": "new"}),
                         ("image", {"image": "ubuntu-24.04", "version": "other"})):
        require(len(grouped([first, {**duplicate, field: value}], [])) == 2,
                f"negative control: changing {field} separates statistical groups")
    for field, value in (("event", "pull_request"), ("head_sha", "source-b")):
        split = fixture()
        last = rerun(split, 1000)
        last["run"][field] = value
        # Reuse genuinely fresh job timestamps from the earlier control.
        last["jobs_pages"][0]["jobs"] = [deepcopy(fresh["raw_attempts"][1]["jobs_pages"][0]["jobs"][0])]
        last["input"] = last["run"]["head_sha"]
        require(len(rebuild(split)["groups"]) == 2, f"identity control: separate {field} groups")
    spec = importlib.util.spec_from_file_location("budget_reader", Path(__file__).with_name("check-gate-budgets.py"))
    budget = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(budget)
    try:
        budget.load_reports([{"per_run": [], "jobs": {}}], {})
    except SystemExit:
        require(True, "legacy reports without verifiable raw records are refused")
    else:
        require(False, "legacy reports without verifiable raw records are refused")
    forged = fixture()
    forged.update(jobs={"gate-1": 0}, per_run=[])
    seen = budget.load_reports([forged], {"ci.yml": {"gate-1": "steps-gate-1"}})["ci.yml"]
    require(seen.for_file("gates.yml").get("gate-1") == 100,
            "observed audit recomputes from raw records rather than cached totals")
    spec = importlib.util.spec_from_file_location("collector", Path(__file__).with_name("gate-observations.py"))
    collector = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(collector)
    require(collector.quality_status(["e"], False) == 1 and
            collector.quality_status([], False) == 0,
            "data quality errors fail the collector by default")
    require(collector.quality_status(["e"], True) == 0,
            "--quality-warnings reports them without failing")
    calls, waits, responses = [], [], []
    clock = [0.0]
    evidence = io.StringIO()
    endpoint = "repos/example/project/actions/runs/1/attempts/1/jobs?token=private-value"
    private_error = "Authorization: Bearer private-value; https://private-value@example.invalid"

    def process(args, **kwargs):
        calls.append(kwargs)
        result, elapsed = responses.pop(0)
        clock[0] += kwargs["timeout"] if elapsed is None else elapsed
        if isinstance(result, Exception):
            raise result
        return collector.subprocess.CompletedProcess(args, *result)

    def sleep(seconds):
        waits.append(seconds)
        clock[0] += seconds

    def reset(*items):
        calls.clear()
        waits.clear()
        clock[0] = 0.0
        evidence.seek(0)
        evidence.truncate()
        responses[:] = items

    def failures():
        return [json.loads(line.removeprefix("gh failure: "))
                for line in evidence.getvalue().splitlines()]

    def refused(action):
        try:
            action()
        except SystemExit as error:
            require(error.code != 0 and "private-value" not in str(error),
                    "failed reads exit nonzero with redacted diagnostics")
        else:
            require(False, "an error response must never become zero samples")

    ok = ((0, "response", ""), 0)
    bad_gateway = ((1, '{"total_count": 0, "workflow_runs": []}',
                    "HTTP 502 " + private_error), 0)
    with patch.object(collector.subprocess, "run", process), \
            patch.object(collector.time, "sleep", sleep), \
            patch.object(collector.time, "monotonic", lambda: clock[0]), \
            redirect_stderr(evidence):
        reset(ok)
        require(collector._gh(["gh", "api", endpoint]) == "response" and
                calls[0]["timeout"] == 30 and not waits and not failures(),
                "successful reads retain stdout with an explicit per-call timeout")
        reset(bad_gateway, ok)
        require(collector._gh(["gh", "api", endpoint]) == "response" and
                len(calls) == 2 and waits == [5],
                "transient API failure retries without a real network or sleep")
        require(failures() == [{"endpoint": endpoint.split("?")[0] + "?[redacted]",
                                "attempt": 1, "error_class": "http_502", "redacted": True}],
                "recovered failures retain endpoint, attempt and class without raw details")
        raw = fixture()
        reset(((0, json.dumps(raw["raw_run_pages"][0]), ""), 0),
              ((0, json.dumps(raw["raw_attempts"][0]["run"]), ""), 0),
              bad_gateway, bad_gateway, bad_gateway)
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "observations.json"
            with patch.object(sys, "argv", ["gate-observations.py", "--repo", "example/project",
                                           "--out", str(target), "--allow-empty", "--quality-warnings"]):
                refused(collector.main)
            require(not target.exists(),
                    "persistent API failure writes no zero-sample report even with --allow-empty")
        require(len(calls) == 5 and waits == [5, 10] and
                [r["attempt"] for r in failures()] == [1, 2, 3] and
                all(r["error_class"] == "http_502" for r in failures()) and
                "private-value" not in evidence.getvalue(),
                "persistent 502 retains all three failed attempts with unchanged backoff")
        reset(((1, "{}", "HTTP 403 timeout " + private_error), 0))
        refused(lambda: collector.gh_json(["gh", "api", endpoint]))
        require(len(calls) == 1 and not waits and failures()[0]["error_class"] == "http_403",
                "non-retryable HTTP refusal stays final even when its body says timeout")
        expired = collector.subprocess.TimeoutExpired(
            ["gh", "api", endpoint], 30, output=b"private-value", stderr=b"private-value")
        reset((expired, None), (expired, None))
        refused(lambda: collector._gh(["gh", "api", endpoint], binary=True))
        require([c["timeout"] for c in calls] == [30, 25] and waits == [5] and
                clock[0] == 60 and [r["error_class"] for r in failures()] == ["timeout", "timeout"] and
                "private-value" not in evidence.getvalue(),
                "timeouts include backoff in the total limit and discard partial output")
        reset((expired, None), ok)
        require(collector._gh(["gh", "api", endpoint]) == "response" and clock[0] == 35 and
                failures()[0]["error_class"] == "timeout",
                "a timeout can recover within the same total deadline")
        reset((bad_gateway[0], 29), (bad_gateway[0], 20))
        refused(lambda: collector._gh(["gh", "api", endpoint]))
        require(len(calls) == 2 and waits == [5] and clock[0] == 54,
                "a retry is refused when its backoff would exhaust the remaining time")
        reset(((1, b"", b"HTTP 502 " + private_error.encode()), 0), ((0, b"archive", b""), 0))
        require(collector._gh(["gh", "api", endpoint], binary=True) == b"archive" and
                len(calls) == 2 and waits == [5] and not calls[0]["text"],
                "binary archive retries preserve bytes and classify decoded errors")
        reset((FileNotFoundError(private_error), 0))
        refused(lambda: collector._gh(["gh", "api", endpoint]))
        require(len(calls) == 1 and not waits and failures()[0]["error_class"] == "os_error" and
                "private-value" not in evidence.getvalue(),
                "process launch failures are final and do not expose exception details")
        # T3a: proxy variables pass through to gh and never leak into diagnostics.
        proxy_url = "http://user:private-value@proxy.invalid:3128"
        with patch.dict(collector.os.environ, {"HTTPS_PROXY": proxy_url}):
            reset(bad_gateway, ok)
            require(collector._gh(["gh", "api", endpoint]) == "response" and
                    calls[0]["env"].get("HTTPS_PROXY") == proxy_url and
                    "private-value" not in evidence.getvalue(),
                    "proxy variables pass through to gh without appearing in diagnostics")
        # T3b: dedicated log timeout budget fits all three full attempts (120 * 3 + 5 + 10 = 375).
        long_expired = collector.subprocess.TimeoutExpired(
            ["gh", "api", endpoint], 120, output=b"private-value", stderr=b"private-value")
        reset((long_expired, None), (long_expired, None), (long_expired, None))
        try:
            collector._gh(["gh", "api", endpoint], binary=True, call_timeout=120, total_timeout=375)
        except SystemExit as error:
            require("375s" in str(error) and "private-value" not in str(error),
                    "log timeout exhaustion reports the actual total limit with redacted details")
        else:
            require(False, "exhausted log timeout must fail")
        require([c["timeout"] for c in calls] == [120, 120, 120] and waits == [5, 10] and
                clock[0] == 375 and [r["error_class"] for r in failures()] == ["timeout"] * 3 and
                "private-value" not in evidence.getvalue(),
                "120s/375s log budget allows three full attempts with 5s and 10s backoff")

    def archive_bytes(entries):
        payload = io.BytesIO()
        with zipfile.ZipFile(payload, "w") as archive:
            for name, text in entries.items():
                archive.writestr(name, text)
        return payload.getvalue()

    a = "Image: ubuntu-24.04\nVersion: actual\nComplete job name: caller / gate\n"
    b = "Image: ubuntu-26.04\nVersion: other\nComplete job name: other / gate\n"
    archived = headers_from_archive(archive_bytes({"0_a.txt": a, "b.txt": b,
                                                 "system.txt": "not an image header"}))
    require(set(archived) == {"caller / gate", "other / gate"} and
            image_from_log(archived["caller / gate"])["image"] == "ubuntu-24.04",
            "attempt archive keeps each complete job name and actual image")
    unnamed = "Image: ubuntu-24.04\nVersion: actual\n"
    require(not headers_from_archive(archive_bytes({"caller _ gate.txt": unnamed})),
            "negative control: archive filenames cannot substitute for job identity")
    try:
        headers_from_archive(archive_bytes({"a.txt": a,
                                           "b.txt": a.replace("24.04", "26.04")}))
    except ValueError:
        require(True, "conflicting image headers for the same complete name are refused")
    else:
        require(False, "conflicting archive identities must not be blended")

    base = fixture([job(1), job(2)])
    entry = base["raw_attempts"][0]
    by_id = {str(j["id"]): "Image: ubuntu-24.04\nVersion: actual\nComplete job name: " +
             j["name"] + "\n" for j in entry["jobs_pages"][0]["jobs"]}
    payload = archive_bytes({key + ".txt": text for key, text in by_id.items()})
    original_io = collector.gh_json, collector.gh_bytes, collector.gh_text, collector.steps_reader

    def json_fetch(args):
        if "/workflows/" in args[-1]:
            return base["raw_run_pages"][0]
        if "/jobs?" in args[-1]:
            return entry["jobs_pages"][0]
        return entry["run"]

    class FixtureSteps:
        reads = {}

        def at(self, source):
            return entry["steps"], None

    try:
        collector.gh_json = json_fetch
        collector.gh_bytes = lambda args: payload
        collector.gh_text = lambda args: by_id[args[-1].split("/")[-2]]
        collector.steps_reader = lambda *args: FixtureSteps()

        def collect_fixture():
            return collector.collect("fixture", "main", "fixture.yml", 1,
                                     collector.parse_since(stamp(0)),
                                     until=collector.parse_since(stamp(100000)))

        batched = collect_fixture()
        require(batched["image_reads"] == {"attempt_archives": 1, "job_fallbacks": 0} and
                not batched["data_quality_errors"] and batched["attempts"][0]["W"] == 200,
                "collector reads one archive for multiple jobs without per-job requests")

        def unavailable(args, **kwargs):
            raise SystemExit("archive not ready")

        collector.gh_bytes = unavailable
        fallback = collect_fixture()
        require(fallback["image_reads"] == {"attempt_archives": 1, "job_fallbacks": 2} and
                fallback["raw_attempts"][0]["image_archive_error"] == "archive not ready" and
                not fallback["data_quality_errors"] and fallback["jobs"] == batched["jobs"],
                "negative control: an unavailable archive falls back without changing measurements")

        # T3d: log_budget applies only to attempt archive and per-job log fallback endpoints.
        seen_budgets = []

        def tracked_json(args):
            seen_budgets.append(("json", (collector.GH_CALL_TIMEOUT, collector.GH_TOTAL_TIMEOUT)))
            return json_fetch(args)

        def tracked_bytes(args, **kwargs):
            budget = (kwargs.get("call_timeout", collector.GH_CALL_TIMEOUT),
                      kwargs.get("total_timeout", collector.GH_TOTAL_TIMEOUT))
            seen_budgets.append(("archive", budget))
            raise SystemExit("archive not ready")

        def tracked_text(args, **kwargs):
            budget = (kwargs.get("call_timeout", collector.GH_CALL_TIMEOUT),
                      kwargs.get("total_timeout", collector.GH_TOTAL_TIMEOUT))
            seen_budgets.append(("job_log", budget))
            return by_id[args[-1].split("/")[-2]]

        collector.gh_json = tracked_json
        collector.gh_bytes = tracked_bytes
        collector.gh_text = tracked_text
        collector.collect("fixture", "main", "fixture.yml", 1,
                          collector.parse_since(stamp(0)),
                          until=collector.parse_since(stamp(100000)),
                          log_budget=(collector.GH_LOG_CALL_TIMEOUT, collector.GH_LOG_TOTAL_TIMEOUT))
        require(all(b == (120, 375) for kind, b in seen_budgets if kind in ("archive", "job_log")) and
                any(kind == "archive" for kind, _ in seen_budgets) and
                any(kind == "job_log" for kind, _ in seen_budgets) and
                all(b == (30, 60) for kind, b in seen_budgets if kind == "json"),
                "log_budget applies to attempt archive and job log fallbacks while JSON keeps 30s/60s")
        seen_budgets.clear()
        collect_fixture()
        require(all(b == (30, 60) for _, b in seen_budgets),
                "negative control: collect without log_budget keeps default 30s/60s everywhere")
    finally:
        collector.gh_json, collector.gh_bytes, collector.gh_text, collector.steps_reader = original_io
    pages = many["raw_attempts"][0]["jobs_pages"]
    calls = []

    def fetch(args):
        calls.append(args[-1])
        return pages[len(calls) - 1]

    require(len(read_pages("fixture", "jobs?", "jobs", fetch)) == 2 and
            calls[-1].endswith("page=2"), "collector fetches and retains the second API page")
    calls.clear()
    try:
        read_pages("fixture", "jobs?", "jobs", lambda args: pages[1])
    except ValueError:
        require(True, "collector refuses a truncated API response")
    else:
        require(False, "collector refuses a truncated API response")
    print(f"OK: {checks} offline observation controls")
    return 0


if __name__ == "__main__":
    sys.exit(selftest())
