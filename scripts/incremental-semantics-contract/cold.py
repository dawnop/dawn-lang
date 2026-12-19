#!/usr/bin/env python3
"""Check the extracted transition against the frozen pre-extraction loop.

Both receive the same loaded inputs and StdCtx in a private subject. The
reference shares unchanged low-level checker/stdlib helpers, but never calls
ModuleStep or the observed fold. Each mutant changes only the new path.

The mutants' anchors live in mutate.py beside this script, where
mutation-anchor-preflight.py proves them exactly-once before any build; main
reads its own group of them from there and applies them with `edit`, as
before, so a drifted one still stops this script before it compiles anything.
"""
import os

# JAR build or JVM artifact oracle; keep this consumer independent of the default chain.
os.environ["DAWN_SEED_CHAIN"] = "jar"
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
import queue
import re
import runpy
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
DAWN = os.environ.get("DAWN_BIN", str(ROOT / "bin/dawn"))
OWNER = "cold transition agrees with the frozen loop on full semantic products"

_WARM_LOCK = threading.Lock()
_WARM_STATE = None
_NATIVE_DAWNC = None
_ACTIVE_PROCS_LOCK = threading.Lock()
_ACTIVE_PROCS = set()


def verify_native_dawnc_path(candidate):
    """Validate candidate via scripts/native_driver_contract.py, or raise ValueError."""
    if not candidate:
        raise ValueError("native dawnc path is empty")
    probe = subprocess.run(
        [sys.executable, "-B", str(ROOT / "scripts/native_driver_contract.py"), candidate],
        capture_output=True, text=True, timeout=30,
    )
    if probe.returncode != 0:
        detail = (probe.stderr or probe.stdout).strip()
        raise ValueError(detail or f"invalid native dawnc: {candidate}")
    lines = [line.strip() for line in probe.stdout.splitlines() if line.strip()]
    if len(lines) != 1:
        raise ValueError(f"unexpected native_driver_contract output: {probe.stdout!r}")
    return lines[0]


def configure_native_dawnc(candidate):
    """Switch shared cold.run/make_slot_tree helpers to a verified native dawnc ELF."""
    global _NATIVE_DAWNC, _WARM_STATE
    resolved = verify_native_dawnc_path(candidate)
    os.environ.pop("DAWN_SEED_CHAIN", None)
    os.environ.pop("DAWN_SEED", None)
    std_dir = ROOT / "std"
    if not os.environ.get("DAWN_STD") and std_dir.is_dir():
        os.environ["DAWN_STD"] = str(std_dir)
    with _WARM_LOCK:
        _NATIVE_DAWNC = resolved
        _WARM_STATE = None
    return resolved


def resolve_optional_dawnc(cli_dawnc, env_fallback=True):
    """Resolve optional --dawnc / DAWNC_BIN; return verified path or None."""
    candidate = cli_dawnc
    if candidate is None and env_fallback:
        candidate = os.environ.get("DAWNC_BIN", "") or None
    if candidate is None:
        return None
    return verify_native_dawnc_path(candidate)


def _available_cpus():
    try:
        return len(os.sched_getaffinity(0))
    except AttributeError:
        return os.cpu_count() or 1


def detect_jobs(n_items=None):
    raw = os.environ.get("DAWN_INCR_MEMO_JOBS", "").strip()
    if raw:
        try:
            jobs = int(raw)
        except ValueError:
            raise RuntimeError(f"DAWN_INCR_MEMO_JOBS must be a positive integer: {raw}")
        if jobs < 1:
            raise RuntimeError(f"DAWN_INCR_MEMO_JOBS must be >= 1: {raw}")
    else:
        jobs = min(_available_cpus(), 4)
    jobs = max(1, jobs)
    if n_items is not None:
        jobs = max(1, min(jobs, n_items))
    return jobs


def detect_heavy_jobs(n_items=None):
    """Concurrency cap for multi-JVM subjects (such as `dawn test selfhost`),
    which spawn both a re-exec compiler JVM and a child test-runner JVM.
    Capping at cpus // 2 on 4-vCPU runners prevents 8-JVM CPU/RAM contention
    and keeps each invocation well below the 300s timeout."""
    raw = os.environ.get("DAWN_INCR_MEMO_TEST_JOBS", "").strip()
    if raw:
        try:
            jobs = int(raw)
        except ValueError:
            raise RuntimeError(f"DAWN_INCR_MEMO_TEST_JOBS must be a positive integer: {raw}")
        if jobs < 1:
            raise RuntimeError(f"DAWN_INCR_MEMO_TEST_JOBS must be >= 1: {raw}")
        jobs = min(jobs, detect_jobs())
    else:
        jobs = min(detect_jobs(), max(1, _available_cpus() // 2))
    jobs = max(1, jobs)
    if n_items is not None:
        jobs = max(1, min(jobs, n_items))
    return jobs


def _ensure_warm():
    global _WARM_STATE
    if _WARM_STATE is not None:
        return _WARM_STATE
    with _WARM_LOCK:
        if _WARM_STATE is not None:
            return _WARM_STATE
        if _NATIVE_DAWNC is not None:
            native_env = os.environ.copy()
            native_env.pop("DAWN_SEED_CHAIN", None)
            native_env.pop("DAWN_SEED", None)
            if not native_env.get("DAWN_STD") and (ROOT / "std").is_dir():
                native_env["DAWN_STD"] = str(ROOT / "std")
            _WARM_STATE = ([_NATIVE_DAWNC], native_env, None)
            return _WARM_STATE
        env = os.environ.copy()
        env["DAWN_SEED_CHAIN"] = "jar"
        if "DAWN_BIN" in os.environ:
            _WARM_STATE = ([DAWN], env, os.environ.get("DAWN_JAVA") or "java")
            return _WARM_STATE
        ver = subprocess.run([DAWN, "--version"], cwd=ROOT, env=env, text=True,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300)
        if ver.returncode != 0:
            raise RuntimeError(f"{DAWN} --version failed\n{ver.stdout}")
        probe_env = env.copy()
        probe_env["DAWN_LAUNCHER_PRINT_JAVA"] = "1"
        java_proc = subprocess.run([DAWN], cwd=ROOT, env=probe_env, text=True,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60)
        if java_proc.returncode != 0 or not java_proc.stdout.strip():
            raise RuntimeError(f"could not resolve launcher java\n{java_proc.stdout}")
        head_java = java_proc.stdout.strip().splitlines()[-1].strip()
        head_jar = ROOT / "build/dawn-selfhost.jar"
        run_env = env.copy()
        if not run_env.get("DAWN_STD") and (ROOT / "std").is_dir():
            run_env["DAWN_STD"] = str(ROOT / "std")
        # Short-lived compiler, re-exec, and test-runner child JVMs default to
        # multi-threaded C2 JIT (~2.3 cores per JVM), saturating 4-vCPU runners
        # when 4 workers run in parallel. C1-only cuts total CPU by ~45-55% on
        # compiler/test harnesses without changing checked semantics; callers
        # can still override via JDK_JAVA_OPTIONS.
        if "JDK_JAVA_OPTIONS" not in run_env:
            run_env["JDK_JAVA_OPTIONS"] = "-XX:TieredStopAtLevel=1"
        cmd_prefix = [
            head_java, "-XX:-UsePerfData", "-Xss512m", "-Xmx2g",
            "-XX:+UseSerialGC", "-jar", str(head_jar),
        ]
        _WARM_STATE = (cmd_prefix, run_env, head_java)
        return _WARM_STATE


def java_bin():
    return _ensure_warm()[2]


def make_slot_tree(slot_root):
    if (slot_root / "selfhost").is_dir():
        return slot_root
    if _NATIVE_DAWNC is not None:
        slot_root.parent.mkdir(parents=True, exist_ok=True)
        res = subprocess.run(
            [sys.executable, "-B", str(ROOT / "scripts/native-source-tree.py"), str(slot_root)],
            capture_output=True, text=True,
        )
        if res.returncode != 0:
            raise RuntimeError(f"native-source-tree failed\n{res.stdout}{res.stderr}")
        return slot_root
    slot_root.mkdir(parents=True, exist_ok=True)
    for directory in ("selfhost", "compiler-plan"):
        shutil.copytree(ROOT / directory, slot_root / directory,
                        ignore=shutil.ignore_patterns("build", ".dawn"))
    (slot_root / "packages").symlink_to(ROOT / "packages", target_is_directory=True)
    return slot_root


def _kill_process_group(proc):
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        pass


def _kill_all_active_procs():
    with _ACTIVE_PROCS_LOCK:
        procs = list(_ACTIVE_PROCS)
    for proc in procs:
        _kill_process_group(proc)


def run_in_slots(base_dir, items, worker_fn, slot_init=None, jobs=None):
    if not items:
        return []
    workers = detect_jobs(len(items)) if jobs is None else max(1, min(jobs, len(items)))
    _ensure_warm()
    slots = queue.Queue()
    for idx in range(workers):
        slot_root = Path(base_dir) / f"slot-{idx}"
        make_slot_tree(slot_root)
        ctx = slot_init(slot_root) if slot_init is not None else slot_root
        slots.put(ctx)

    stop = threading.Event()

    def run_one(item):
        if stop.is_set():
            return None
        ctx = slots.get()
        try:
            if stop.is_set():
                return None
            return worker_fn(ctx, item)
        finally:
            slots.put(ctx)

    if workers == 1:
        return [run_one(item) for item in items]
    results = [None] * len(items)
    with ThreadPoolExecutor(max_workers=workers) as pool:
        future_to_idx = {pool.submit(run_one, item): idx for idx, item in enumerate(items)}
        try:
            for future in as_completed(future_to_idx):
                idx = future_to_idx[future]
                results[idx] = future.result()
        except BaseException:
            stop.set()
            for future in future_to_idx:
                future.cancel()
            _kill_all_active_procs()
            raise
    return results


# A probe reads checker state, and checker state is `pub(pkg)` to the compiler
# package, so a probe is a module of the private compiler copy, written to
# `selfhost/src/contract/<name>.dawn`, rather than a module of the fixture. The
# fixture is only the entry `dawn build` needs: a `main` forwarding to the
# probe's. An oracle that loads a probe by reflection names it by this prefix.
PROBE_CLASS_PREFIX = "dawn$pkg$selfhost.contract."


def install_probe(root, modules, entry="reference", fixture=None):
    """Write `modules` ({name: source}) into root's compiler copy under
    contract/, and a fixture whose main forwards to `entry`.main()."""
    contract = root / "selfhost/src/contract"
    contract.mkdir(parents=True, exist_ok=True)
    for name, text in modules.items():
        (contract / (name + ".dawn")).write_text(text)
    fixture = fixture or root / "scripts/incremental-semantics-contract"
    (fixture / "src").mkdir(parents=True, exist_ok=True)
    shutil.copyfile(HERE / "dawn.toml", fixture / "dawn.toml")
    # a project's entry module is src/main.dawn (spec §10.5)
    (fixture / "src/main.dawn").write_text(
        f"use compiler/contract/{entry}\n\npub fn main() -> Unit !io = {entry}.main()\n")
    return fixture


def run(*args, timeout=300, tiered_c1=True):
    cmd_prefix, env, _ = _ensure_warm()
    run_env = env
    if not tiered_c1 and "JDK_JAVA_OPTIONS" not in os.environ:
        run_env = env.copy()
        run_env.pop("JDK_JAVA_OPTIONS", None)
    proc = subprocess.Popen(
        [*cmd_prefix, *map(str, args)],
        cwd=ROOT, env=run_env, text=True,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        start_new_session=True,
    )
    with _ACTIVE_PROCS_LOCK:
        _ACTIVE_PROCS.add(proc)
    try:
        output, _ = proc.communicate(timeout=timeout)
    except BaseException:
        _kill_process_group(proc)
        raise
    finally:
        with _ACTIVE_PROCS_LOCK:
            _ACTIVE_PROCS.discard(proc)
    return proc.returncode, output


def edit(text, old, new):
    if text.count(old) != 1:
        raise RuntimeError(f"cold mutation anchor drifted: {old!r}")
    return text.replace(old, new)


def owned(mutations, owner):
    """One harness's group of mutate.py's MUTATIONS, in registry order, keyed by
    the name without its `<owner>/` prefix."""
    prefix = owner + "/"
    group = {name[len(prefix):]: edits for name, edits in mutations.items()
             if name.startswith(prefix)}
    if not group:
        raise RuntimeError(f"mutate.py has no mutations owned by {owner}")
    return group


def apply(text, edits, rel):
    """Apply one registry mutation's edits, all of them to `rel`, to its text."""
    for path, old, new in edits:
        if path != rel:
            raise RuntimeError(f"a mutation applied to {rel} edits {path}")
        text = edit(text, old, new)
    return text


def main():
    started = time.monotonic()
    original = (ROOT / "selfhost/src/driver/analyze.dawn").read_text()
    reference = (HERE / "reference-loop.dawn.txt").read_text()
    probe_source = (HERE / "reference-tests.dawn.txt").read_text()
    variants = owned(runpy.run_path(str(HERE / "mutate.py"))["MUTATIONS"], "cold")
    subjects = [("positive", original)]
    for name, edits in variants.items():
        source = original
        for rel, old, new in edits:
            if rel != "selfhost/src/driver/analyze.dawn":
                raise RuntimeError(f"{name}: cold mutates driver/analyze.dawn only, not {rel}")
            source = edit(source, old, new)
        subjects.append((name, source))
    with tempfile.TemporaryDirectory(prefix="dawn-cold-reference-") as temp:
        base = Path(temp)
        classes = base / "classes"
        classes.mkdir()
        subprocess.run(["javac", "--release", "21", "-d", str(classes),
                        str(HERE / "SemanticSnapshot.java")], check=True)
        oracle = base / "snapshot.jar"
        subprocess.run(["jar", "cf", str(oracle), "-C", str(classes), "."], check=True)

        def init_slot(slot_root):
            fixture = install_probe(slot_root, {"reference": probe_source})
            return slot_root, fixture

        def run_subject(ctx, item):
            slot_root, fixture = ctx
            name, source = item
            driver = slot_root / "selfhost/src/driver/analyze.dawn"
            jar_path = slot_root / "subject.jar"
            try:
                driver.write_text(source + "\n" + reference)
                status, output = run("build", "--cp", oracle, fixture, "-o", jar_path)
                if status:
                    raise RuntimeError(f"{name} did not compile\n{output}")
                result = subprocess.run(
                    [java_bin(), "-XX:-UsePerfData", "-XX:TieredStopAtLevel=1",
                     "-Xss64m", "-Xmx2g", "-XX:+UseSerialGC",
                     "-cp", str(oracle) + os.pathsep + str(jar_path),
                     "contract.SemanticSnapshot"],
                    cwd=ROOT, text=True,
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300)
                status, output = result.returncode, result.stdout
                if name == "positive":
                    if status or not re.search(r"^PASS\s+.*" + re.escape(OWNER), output, re.M):
                        raise RuntimeError(f"frozen-loop positive failed\n{output}")
                elif not status or not re.search(r"^FAIL\s+.*" + re.escape(OWNER), output, re.M):
                    raise RuntimeError(f"{name} missed the frozen-loop assertion\n{output}")
                return f"OK: frozen-loop {name}"
            finally:
                driver.write_text(original)
                if jar_path.exists():
                    jar_path.unlink()

        for line in run_in_slots(base, subjects, run_subject, slot_init=init_slot):
            print(line, flush=True)
    print(f"OK: full-product cold reference, {len(variants)} compiling mutants; elapsed={time.monotonic()-started:.2f}s")


if __name__ == "__main__":
    main()
