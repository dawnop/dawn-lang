#!/usr/bin/env python3
"""Check delivered types and actual environments through both compiler frontends.

The manifest distinguishes ordinary type hiding from real resources, witnesses
and invariant storage. Refusals name the owning rule so an unrelated parser or
setup failure cannot stand in for a semantic result.
"""
import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import time

HERE = Path(__file__).resolve().parent
CASES = json.loads((HERE / "cases.json").read_text())


def observe(run, compiler, case, output, expected=None, diagnostic=None, std=None,
            embedded=False, env=None):
    source = HERE / "cases" / (case + ".dawn")
    wanted = CASES[case]["exit"] if expected is None else expected
    args = [*compiler, "check"]
    if not embedded:
        args.extend(["--std", std or HERE.parents[1] / "std"])
    kwargs = {"expected": wanted}
    if env is not None:
        kwargs["env"] = env
    result, _ = run([*args, source], output, **kwargs)
    if wanted:
        fragment = CASES[case].get("diagnostic", "") if diagnostic is None else diagnostic
        if not fragment or fragment not in result.stdout or str(source) + ":" not in result.stdout:
            raise RuntimeError(f"{case}: the owning source refusal was not observed:\n{result.stdout}")
    return result


def matrix(run, compilers, out, jobs=1, names=None, embedded=False, native_opt=None,
           run_env=None, prelude_task=None):
    names = list(CASES) if names is None else list(names)
    if not names or len(set(names)) != len(names) or any(n not in CASES for n in names):
        raise ValueError('Empty, duplicate or unknown source case selector')
    rows = []
    for backend, compiler in compilers:
        def case(item):
            name, contract = item
            started = time.monotonic()
            work = out / (backend + "-" + name)
            work.mkdir()
            source = HERE / "cases" / (name + ".dawn")
            observe(run, compiler, name, work / "check.log", embedded=embedded, env=run_env)
            run_args = [*compiler, "run"]
            if backend == "native" and native_opt:
                run_args.append(native_opt)
            if not embedded:
                run_args.extend(["--std", HERE.parents[1] / "std"])
            run_args.append(source)
            kwargs = {"expected": contract["exit"]}
            if run_env is not None:
                kwargs["env"] = run_env
            result, _ = run(run_args, work / "run.log", **kwargs)
            if contract["exit"] == 0:
                if result.stdout != contract["stdout"]:
                    raise RuntimeError(f"{backend} {name}: runtime output mismatch: {result.stdout!r}")
            elif contract["diagnostic"] not in result.stdout:
                raise RuntimeError(f"{backend} {name}: run did not retain the check refusal")
            return dict(backend=backend, case=name, checked=True, ran=True,
                        exit=contract["exit"], started=started, ended=time.monotonic())

        # A case owns its check, run and logs. Only completed whole cases may
        # report success; futures retain registry order and join all workers
        # before either the next backend or the caller's temporary cleanup.
        telemetry_seconds = 0.0
        with ThreadPoolExecutor(max_workers=jobs) as workers:
            prelude_future = None
            if prelude_task is not None and backend == "native":
                prelude_future = workers.submit(prelude_task)
            futures = [workers.submit(case, (n, CASES[n])) for n in names]
            for future in futures:
                row = future.result()
                telemetry_start = time.monotonic()
                rows.append(row)
                (out / "summary-cases.json").write_text(json.dumps(rows, indent=2) + "\n")
                print("CAPTURE_TASK " + json.dumps(row, sort_keys=True), flush=True)
                print(f"PASS {backend} {row['case']}: check and run", flush=True)
                telemetry_seconds += time.monotonic() - telemetry_start
            if prelude_future is not None:
                prelude_future.result()
        print("CAPTURE_TELEMETRY " + json.dumps(dict(phase=backend + "_case_results", seconds=telemetry_seconds)), flush=True)
    return rows
