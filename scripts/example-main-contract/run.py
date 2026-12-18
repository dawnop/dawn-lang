#!/usr/bin/env python3
"""Run every gallery entry point against its byte-exact registry contract."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import json
import os

# JVM CLI regression oracle; keep this consumer independent of the default chain.
os.environ["DAWN_SEED_CHAIN"] = "jar"
from pathlib import Path, PurePosixPath
import signal
import subprocess
import sys
import time
from typing import Any


ROOT = Path(__file__).resolve().parents[2]
REGISTRY = Path(__file__).with_name("registry.json")
TIMEOUT_SECONDS = 120
GROUP_TERM_SECONDS = 0.25
GROUP_KILL_SECONDS = 5.0

TOP_LEVEL_FIELDS = {"schema", "targets"}
TARGET_FIELDS = {"target", "cases"}
CASE_FIELDS = {"name", "argv", "stdin", "stdout", "stderr", "exit"}


class ContractError(Exception):
    pass


def reject_duplicate_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for key, value in pairs:
        if key in out:
            raise ContractError(f"registry repeats key {key!r}")
        out[key] = value
    return out


def load_registry() -> dict[str, Any]:
    try:
        with REGISTRY.open(encoding="utf-8") as source:
            value = json.load(source, object_pairs_hook=reject_duplicate_keys)
    except (OSError, json.JSONDecodeError) as error:
        raise ContractError(f"cannot read {REGISTRY.relative_to(ROOT)}: {error}") from error
    if not isinstance(value, dict):
        raise ContractError("registry root must be an object")
    require_fields("registry root", value, TOP_LEVEL_FIELDS)
    if type(value["schema"]) is not int or value["schema"] != 1:
        raise ContractError("registry schema must be the integer 1")
    if not isinstance(value["targets"], list):
        raise ContractError("registry targets must be a list")
    return value


def require_fields(where: str, value: dict[str, Any], expected: set[str]) -> None:
    actual = set(value)
    if actual == expected:
        return
    missing = sorted(expected - actual)
    extra = sorted(actual - expected)
    details = []
    if missing:
        details.append(f"missing {missing}")
    if extra:
        details.append(f"unknown {extra}")
    raise ContractError(f"{where} has invalid fields: {', '.join(details)}")


def normalized_target(value: Any, where: str) -> str:
    if not isinstance(value, str) or not value:
        raise ContractError(f"{where} target must be a non-empty string")
    path = PurePosixPath(value)
    if path.is_absolute() or path.parts[:1] != ("examples",):
        raise ContractError(f"{where} target must be relative and start with examples/")
    if any(part in {"", ".", ".."} for part in path.parts) or str(path) != value:
        raise ContractError(f"{where} target is not normalized: {value!r}")
    return value


def validate_case(value: Any, target: str, index: int, names: set[str]) -> dict[str, Any]:
    where = f"{target} case #{index + 1}"
    if not isinstance(value, dict):
        raise ContractError(f"{where} must be an object")
    require_fields(where, value, CASE_FIELDS)
    name = value["name"]
    if not isinstance(name, str) or not name:
        raise ContractError(f"{where} name must be a non-empty string")
    if name in names:
        raise ContractError(f"case name {name!r} is not unique")
    names.add(name)
    argv = value["argv"]
    if not isinstance(argv, list) or any(not isinstance(arg, str) for arg in argv):
        raise ContractError(f"{where} argv must be a list of strings")
    if any("\0" in arg for arg in argv):
        raise ContractError(f"{where} argv contains a NUL byte")
    for field in ("stdin", "stdout", "stderr"):
        if not isinstance(value[field], str):
            raise ContractError(f"{where} {field} must be a string")
    if type(value["exit"]) is not int:
        raise ContractError(f"{where} exit must be an integer")
    return value


def validate_targets(registry: dict[str, Any]) -> dict[str, list[dict[str, Any]]]:
    targets: dict[str, list[dict[str, Any]]] = {}
    names: set[str] = set()
    for index, value in enumerate(registry["targets"]):
        where = f"registry target #{index + 1}"
        if not isinstance(value, dict):
            raise ContractError(f"{where} must be an object")
        require_fields(where, value, TARGET_FIELDS)
        target = normalized_target(value["target"], where)
        if target in targets:
            raise ContractError(f"registry repeats target {target}")
        cases = value["cases"]
        if not isinstance(cases, list) or not cases:
            raise ContractError(f"{target} must register at least one case")
        validated_cases = [
            validate_case(case, target, case_index, names)
            for case_index, case in enumerate(cases)
        ]
        if not any(case["exit"] == 0 for case in validated_cases):
            raise ContractError(f"{target} must register at least one successful case")
        targets[target] = validated_cases
    return targets


def discover_gallery_units() -> set[str]:
    examples = ROOT / "examples"
    if not examples.is_dir():
        raise ContractError("examples/ is missing or is not a directory")
    found: set[str] = set()
    try:
        groups = sorted(examples.iterdir())
        for group in groups:
            if not group.is_dir():
                continue
            for entry in sorted(group.iterdir()):
                if entry.is_file() and entry.suffix == ".dawn":
                    target = entry
                elif entry.is_dir() and (entry / "src").is_dir():
                    target = entry
                else:
                    continue
                found.add(target.relative_to(ROOT).as_posix())
    except OSError as error:
        raise ContractError(f"cannot discover gallery units: {error}") from error
    return found


def check_bijection(
    registered: dict[str, list[dict[str, Any]]], discovered: set[str]
) -> None:
    missing = sorted(set(discovered) - set(registered))
    ghosts = sorted(set(registered) - set(discovered))
    if not missing and not ghosts:
        return
    details = []
    if missing:
        details.append("unregistered gallery unit(s): " + ", ".join(missing))
    if ghosts:
        details.append("registry target(s) with no gallery unit: " + ", ".join(ghosts))
    raise ContractError("; ".join(details))


def process_group_exists(group_id: int) -> bool:
    try:
        os.killpg(group_id, 0)
    except ProcessLookupError:
        return False
    return True


def wait_for_process_group(group_id: int, timeout: float) -> bool:
    deadline = time.monotonic() + timeout
    while process_group_exists(group_id):
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.01)
    return True


def cleanup_residual_process_group(group_id: int) -> str | None:
    if not process_group_exists(group_id):
        return None
    try:
        os.killpg(group_id, signal.SIGTERM)
    except ProcessLookupError:
        return None
    except OSError as error:
        return f"could not terminate residual process group {group_id}: {error}"
    if wait_for_process_group(group_id, GROUP_TERM_SECONDS):
        return None
    try:
        os.killpg(group_id, signal.SIGKILL)
    except ProcessLookupError:
        return None
    except OSError as error:
        return f"could not kill residual process group {group_id}: {error}"
    if wait_for_process_group(group_id, GROUP_KILL_SECONDS):
        return None
    return f"residual process group {group_id} survived SIGKILL"


def kill_process_group(group_id: int) -> str | None:
    try:
        os.killpg(group_id, signal.SIGKILL)
    except ProcessLookupError:
        return None
    except OSError as error:
        return f"could not kill process group {group_id}: {error}"
    return None


def detect_jobs(n_items: int) -> int:
    raw = os.environ.get("DAWN_EXAMPLE_MAIN_JOBS", "").strip()
    if raw:
        try:
            jobs = int(raw)
        except ValueError as error:
            raise ContractError(
                f"DAWN_EXAMPLE_MAIN_JOBS must be a positive integer: {raw}"
            ) from error
        if jobs < 1:
            raise ContractError(f"DAWN_EXAMPLE_MAIN_JOBS must be >= 1: {raw}")
    else:
        try:
            cpus = len(os.sched_getaffinity(0))
        except AttributeError:
            cpus = os.cpu_count() or 1
        jobs = min(cpus, 4)
    return max(1, min(jobs, max(1, n_items)))


def resolve_dawn_runner() -> tuple[list[str] | None, dict[str, str] | None]:
    launcher = ROOT / "bin" / "dawn"
    jar = ROOT / "build" / "dawn-selfhost.jar"
    if not jar.is_file() or not launcher.is_file():
        return None, None
    env = os.environ.copy()
    env["DAWN_SEED_CHAIN"] = "jar"
    if (ROOT / "selfhost").is_dir():
        warm = subprocess.run(
            [str(launcher), "--version"],
            cwd=ROOT,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=300,
        )
        if warm.returncode != 0:
            return None, None
    probe_env = env.copy()
    probe_env["DAWN_LAUNCHER_PRINT_JAVA"] = "1"
    probe = subprocess.run(
        [str(launcher)],
        cwd=ROOT,
        env=probe_env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=60,
    )
    if probe.returncode != 0 or not probe.stdout.strip():
        return None, None
    head_java = probe.stdout.strip().splitlines()[-1].strip()
    if not head_java or not Path(head_java).is_file():
        return None, None
    run_env = env.copy()
    if not run_env.get("DAWN_STD") and (ROOT / "std").is_dir():
        run_env["DAWN_STD"] = str(ROOT / "std")
    return [
        head_java,
        "-XX:-UsePerfData",
        "-XX:TieredStopAtLevel=1",
        "-Xss512m",
        "-Xmx2g",
        "-XX:+UseSerialGC",
        "-jar",
        str(jar),
    ], run_env


def is_jvm_only_target(target: str) -> bool:
    path = ROOT / target
    if path.is_file():
        return "use java" in path.read_text(encoding="utf-8", errors="ignore")
    if path.is_dir():
        manifest = path / "dawn.toml"
        if manifest.is_file() and "[java-deps]" in manifest.read_text(encoding="utf-8", errors="ignore"):
            return True
        for src in path.rglob("*.dawn"):
            if "use java" in src.read_text(encoding="utf-8", errors="ignore"):
                return True
    return False


def verify_native_refusal(dawnc: str, target: str) -> list[str]:
    proc = subprocess.run(
        [dawnc, "check", "--std", str(ROOT / "std"), target],
        cwd=ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=TIMEOUT_SECONDS,
    )
    if proc.returncode == 0:
        return [f"expected native dawnc check to refuse jvm-only target {target}, got exit 0"]
    return []


def run_case(
    target: str,
    case: dict[str, Any],
    cmd_prefix: list[str] | None = None,
    run_env: dict[str, str] | None = None,
    native_flags: list[str] | None = None,
) -> list[str]:
    if cmd_prefix:
        command = [*cmd_prefix, "run", *(native_flags or []), target]
    else:
        command = [str(ROOT / "bin" / "dawn"), "run", target]
    if case["argv"]:
        command.extend(["--", *case["argv"]])
    process = subprocess.Popen(
        command,
        cwd=ROOT,
        env=run_env,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )
    try:
        stdout, stderr = process.communicate(
            input=case["stdin"].encode("utf-8"), timeout=TIMEOUT_SECONDS
        )
    except subprocess.TimeoutExpired:
        cleanup_problem = kill_process_group(process.pid)
        stdout, stderr = process.communicate()
        if cleanup_problem is None and not wait_for_process_group(
            process.pid, GROUP_KILL_SECONDS
        ):
            cleanup_problem = f"process group {process.pid} survived SIGKILL"
        problems = [
            f"timed out after {TIMEOUT_SECONDS}s; killed process group {process.pid}; "
            f"stdout={stdout!r}; stderr={stderr!r}"
        ]
        if cleanup_problem is not None:
            problems.append(cleanup_problem)
        return problems
    except BaseException:
        kill_process_group(process.pid)
        process.communicate()
        raise

    failures = []
    cleanup_problem = cleanup_residual_process_group(process.pid)
    if cleanup_problem is not None:
        failures.append(cleanup_problem)
    expected_stdout = case["stdout"].encode("utf-8")
    expected_stderr = case["stderr"].encode("utf-8")
    if stdout != expected_stdout:
        failures.append(f"stdout expected {expected_stdout!r}, got {stdout!r}")
    if stderr != expected_stderr:
        failures.append(f"stderr expected {expected_stderr!r}, got {stderr!r}")
    if process.returncode != case["exit"]:
        failures.append(f"exit expected {case['exit']}, got {process.returncode}")
    return failures


def main() -> int:
    # `--target` runs one registered entry and nothing else. It exists for
    # settlement: when selfhost-run-diff.sh accepts a declared `run ... example`
    # difference, it holds that settlement to this registry with exactly this
    # mode, because the registry pin is an in-repo expectation no Emit-Change
    # declaration can cover (ab116b1 declared the chars change, run-diff noted
    # it, and the stale pin in registry.json still red CI a day later).
    argv = sys.argv[1:]
    only: str | None = None
    dawnc_arg: str | None = None
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--target":
            if i + 1 >= len(argv) or only is not None:
                print("usage: run.py [--target examples/<group>/<unit>] [--dawnc <path>]", file=sys.stderr)
                return 2
            only = argv[i + 1]
            i += 2
        elif arg == "--dawnc":
            if i + 1 >= len(argv) or dawnc_arg is not None:
                print("usage: run.py [--target examples/<group>/<unit>] [--dawnc <path>]", file=sys.stderr)
                return 2
            dawnc_arg = argv[i + 1]
            i += 2
        elif arg.startswith("--dawnc="):
            if dawnc_arg is not None:
                print("usage: run.py [--target examples/<group>/<unit>] [--dawnc <path>]", file=sys.stderr)
                return 2
            dawnc_arg = arg.split("=", 1)[1]
            i += 1
        else:
            print("usage: run.py [--target examples/<group>/<unit>] [--dawnc <path>]", file=sys.stderr)
            return 2

    dawnc: str | None = None
    dawnc_raw = dawnc_arg if dawnc_arg is not None else os.environ.get("DAWNC_BIN")
    if dawnc_raw is not None:
        scripts_dir = str(Path(__file__).resolve().parents[1])
        if scripts_dir not in sys.path:
            sys.path.insert(0, scripts_dir)
        from native_driver_contract import verify_native_dawnc
        try:
            dawnc, _ = verify_native_dawnc(dawnc_raw)
        except ValueError as err:
            print(f"example-main-contract: {err}", file=sys.stderr)
            return 2

    try:
        registered = validate_targets(load_registry())
        if only is None:
            discovered = discover_gallery_units()
            check_bijection(registered, discovered)
        elif only in registered:
            registered = {only: registered[only]}
        else:
            raise ContractError(
                f"no registry entry pins {only}; a changed example output needs "
                "its scripts/example-main-contract/registry.json entry updated "
                "in the same batch"
            )
        all_items = [
            (target, case)
            for target, target_cases in registered.items()
            for case in target_cases
        ]
        jobs = detect_jobs(len(all_items))
    except ContractError as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1

    native_flags: list[str] | None = None
    if dawnc is not None:
        cmd_prefix = [dawnc]
        run_env = os.environ.copy()
        run_env.pop("DAWN_SEED_CHAIN", None)
        if not run_env.get("DAWN_STD") and (ROOT / "std").is_dir():
            run_env["DAWN_STD"] = str(ROOT / "std")
        native_flags = ["-O0", "--std", str(ROOT / "std")]
    else:
        cmd_prefix, run_env = resolve_dawn_runner()

    jvm_only_targets: set[str] = set()
    if dawnc is not None:
        for target in registered:
            if is_jvm_only_target(target):
                jvm_only_targets.add(target)

    def execute(item: tuple[str, dict[str, Any]]) -> list[str]:
        target, case = item
        try:
            if dawnc is not None and target in jvm_only_targets:
                return verify_native_refusal(dawnc, target)
            return run_case(
                target,
                case,
                cmd_prefix=cmd_prefix,
                run_env=run_env,
                native_flags=native_flags,
            )
        except OSError as error:
            return [f"could not start dawn: {error}"]

    if jobs <= 1 or len(all_items) <= 1:
        results = [execute(item) for item in all_items]
    else:
        with ThreadPoolExecutor(max_workers=jobs) as pool:
            results = list(pool.map(execute, all_items))

    failures = 0
    skipped = 0
    cases = len(all_items)
    for (target, case), problems in zip(all_items, results):
        label = f"{target} :: {case['name']}"
        if dawnc is not None and target in jvm_only_targets and not problems:
            skipped += 1
            print(f"SKIP {label} (jvm-only use-java; native check refusal verified)")
            continue
        print(f"== {label}")
        if problems:
            failures += 1
            for problem in problems:
                print(f"FAIL: {label}: {problem}", file=sys.stderr)

    if failures:
        print(f"FAIL: {failures}/{cases} example main contract(s) failed", file=sys.stderr)
        return 1
    if dawnc is not None:
        ran = cases - skipped
        print(
            f"OK: {ran} native case(s) matched stdout, stderr, and exit exactly "
            f"({skipped} jvm-only use-java case(s) refusal-verified under --dawnc)"
        )
    elif only is None:
        print(
            f"OK: {cases} case(s) cover {len(discovered)} gallery unit(s); "
            "stdout, stderr, and exit matched exactly"
        )
    else:
        print(
            f"OK: {cases} case(s) pin {only}; "
            "stdout, stderr, and exit matched exactly"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
