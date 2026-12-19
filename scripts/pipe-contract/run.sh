#!/usr/bin/env bash
# SYN-05's general pipe: `|>` inserts an argument into whatever call the right
# side already is, and does nothing else.
#
# One assertion set, run against two kinds of compiler. Against the real one
# every assertion must pass: that is the fixture contract, plus the two legs no
# corpus can see (the editor's typed-child mapping under a dotted callee, and
# formatter idempotence over the shapes the pipe newly admits). Against each
# mutant the same set produces a *red set*, which is compared with the recorded
# `matrix.txt`.
#
# Running the whole set against every mutant, rather than just its owner, is
# the point. An assertion two mutants can redden is owned by neither, and that
# property rots silently unless the matrix that established it is the gate.
# `matrix.py` checks it in both directions; see its docstring.
#
# A mutant must compile and answer `--version` before any of this counts:
# "the mutant did not build" proves nothing about a rule.
#
#   ./scripts/pipe-contract/run.sh                        # everything
#   ./scripts/pipe-contract/run.sh --dawnc <native dawnc> # zero-Java native mode
#   ./scripts/pipe-contract/run.sh --shard 1/2            # CI's split
#   ./scripts/pipe-contract/run.sh --only append-left-argument
#   ./scripts/pipe-contract/run.sh --record               # re-record matrix.txt
#
# Sharding exists because a mutant costs one whole compiler build. Every shard
# runs the fixture contract and validates the whole ownership structure, which
# reads the record and needs no build; the mutants are divided round-robin.
#
# Performance notes (no assertions or mutants skipped):
# - Warm the launcher once and resolve its exact JDK via DAWN_LAUNCHER_PRINT_JAVA
#   so baseline and mutant invocations skip repeated full-tree stamp hashing.
# - Use -XX:TieredStopAtLevel=1 for concurrent compiler builds (byte-identical
#   JAR output with lower C2 thread contention) and add -XX:+UseSerialGC for
#   short-lived compiler/LSP/fmt probes. `dawn run` still spawns a fresh child
#   JVM with default runtime flags for the compiled program itself.
# - Batch the four `__check` cases into one invocation per compiler (falling
#   back to per-file checks on any non-zero exit or missing target header).
# - Run baseline probes, mutant builds, and mutant probes through one bounded
#   worker pool (default min(sched_affinity, 4), overridable via
#   DAWN_PIPE_CONTRACT_JOBS) while printing results in original declaration order.
set -euo pipefail

# JAR build or JVM artifact oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
custom_dawn=0
if [ -n "${DAWN_BIN:-}" ]; then
  custom_dawn=1
fi
dawn=${DAWN_BIN:-"$root/bin/dawn"}
case "$dawn" in /*) ;; *) dawn="$root/$dawn" ;; esac
here="$root/scripts/pipe-contract"
cases="$here/cases"
record="$here/matrix.txt"

shard_i=1
shard_n=1
only=
recording=
dawnc="${DAWNC_BIN:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --shard)
      [ "$#" -ge 2 ] || { echo "usage: run.sh [--shard i/n] [--only name] [--record] [--dawnc <native dawnc>]" >&2; exit 2; }
      shard_i=${2%%/*}; shard_n=${2##*/}; shift 2 ;;
    --only)
      [ "$#" -ge 2 ] || { echo "usage: run.sh [--shard i/n] [--only name] [--record] [--dawnc <native dawnc>]" >&2; exit 2; }
      only=$2; shift 2 ;;
    --record)
      recording=1; shift ;;
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: run.sh [--shard i/n] [--only name] [--record] [--dawnc <native dawnc>]" >&2; exit 2; }
      dawnc="$2"; shift 2 ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: run.sh [--shard i/n] [--only name] [--record] [--dawnc <native dawnc>]" >&2; exit 2; }
      shift ;;
    *)
      echo "usage: run.sh [--shard i/n] [--only name] [--record] [--dawnc <native dawnc>]" >&2
      exit 2 ;;
  esac
done

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/pipe-contract.XXXXXX")
trap 'rm -rf "$work"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

if [ -n "${DAWN_PIPE_CONTRACT_JOBS:-}" ]; then
  case "$DAWN_PIPE_CONTRACT_JOBS" in
    *[!0-9]*|0)
      fail "DAWN_PIPE_CONTRACT_JOBS must be a positive integer, got '$DAWN_PIPE_CONTRACT_JOBS'"
      ;;
  esac
fi

dawn_java=
dawn_jar=
if [ -z "$dawnc" ]; then
  # Warm the launcher once so build/dawn-selfhost.jar is current before workers start.
  "$dawn" --version > /dev/null

  # Resolve the launcher's exact JDK when using the default bin/dawn wrapper so
  # every worker uses the same JDK without repeating the full-tree stamp walk.
  if [ "$custom_dawn" -eq 0 ] && [ -f "$root/build/dawn-selfhost.jar" ]; then
    dawn_java=$(DAWN_LAUNCHER_PRINT_JAVA=1 "$dawn")
    dawn_jar="$root/build/dawn-selfhost.jar"
  else
    dawn_java=$(command -v java)
  fi
fi

python3 "$here/matrix.py" --selftest > "$work/selftest.out" || {
  cat "$work/selftest.out" >&2
  fail "the matrix checker's own perturbations no longer fail it"
}
echo "OK   matrix.py refuses each perturbation of a record"

# Keep explicit references to the corpus, probe, and mutation helpers visible
# here for static gate dependency tracing.
pipe_fmt_fixture="$root/scripts/grammar-corpus/accept/pipe_general.dawn"
pipe_hover_script="$here/hover.py"
pipe_mutate_script="$here/mutate.py"
pipe_matrix_script="$here/matrix.py"
pipe_probe_dir="$here/probe"
pipe_probe_main="$here/probe/src/main.dawn"
pipe_selfhost_dir="$root/selfhost"
pipe_packages_dir="$root/packages"
pipe_plan_dir="$root/compiler-plan"
pipe_native_source_tree="$root/scripts/native-source-tree.py"
pipe_cc_units="$root/scripts/cc-mutant-units.py"
observed="$work/observed.txt"

python3 -B - \
  "$root" "$cases" "$record" "$work" "$observed" \
  "$dawn" "$dawn_java" "$dawn_jar" "$custom_dawn" "$dawnc" \
  "$shard_i" "$shard_n" "$only" "$recording" \
  "$pipe_fmt_fixture" "$pipe_hover_script" "$pipe_mutate_script" \
  "$pipe_matrix_script" "$pipe_probe_dir" "$pipe_probe_main" \
  "$pipe_selfhost_dir" "$pipe_packages_dir" "$pipe_plan_dir" \
  "$pipe_native_source_tree" "$pipe_cc_units" <<'PY'
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
import os
from pathlib import Path
import shlex
import shutil
import stat
import subprocess
import sys

(
    root,
    cases,
    record,
    work,
    observed_path,
    dawn_bin,
    dawn_java,
    dawn_jar,
    custom_dawn_str,
    dawnc_bin,
    shard_i_str,
    shard_n_str,
    only,
    recording,
    fmt_fixture,
    hover_script,
    mutate_script,
    matrix_script,
    probe_dir,
    probe_main,
    selfhost_dir,
    packages_dir,
    plan_dir,
    native_source_tree,
    cc_units,
) = sys.argv[1:26]

custom_dawn = custom_dawn_str == "1"
shard_i = int(shard_i_str)
shard_n = int(shard_n_str)

VALUE_CASES = [
    ("bare_ctor", "7"),
    ("applied_ctor", "7"),
    ("qualified", "true"),
    ("method", "Some(20)"),
    ("field_fn", "50"),
    ("nested", "3"),
    ("nullary", "42"),
    ("order", "ab"),
    ("assoc", "6"),
]

EVAL_TRACE = "eval callee\neval lhs\neval arg\ntotal=3"

CHECK_CASES = [
    ("named_arg_refused", "named_arg.dawn"),
    ("or_rhs_message", "or_rhs.dawn"),
    ("module_member", "module_member.dawn"),
    ("record_apply", "record_apply.dawn"),
]

HOVER_SPECS = [
    ("hover_qcall_written", "y => y + 1", "fn(Int) -> Int"),
    ("hover_qcall_piped", "z => z + 1", "fn(Int) -> Int"),
    ("hover_qctor_written", "v.One(7)+2", "One(v: Int): Box"),
    ("hover_qctor_piped", "v.One()+2", "One(v: Int): Box"),
    ("hover_qctor_arg", "One(7)+4", "Int"),
]

ASSERTION_ORDER = (
    [name for name, _ in VALUE_CASES]
    + ["eval_trace", "eval_callee_first"]
    + [name for name, _ in CHECK_CASES]
    + ["probe_runs"]
    + [name for name, _, _ in HOVER_SPECS]
    + ["fmt_fixpoint"]
)

MUTANTS = [
    "refuse-constructor-rhs",
    "drop-method-prepend",
    "append-left-argument",
    "wrap-nested-call",
    "rebuild-arguments-positionally",
    "parse-rhs-at-pipe-level",
    "parse-rhs-one-level-tighter",
    "hoist-left-before-callee",
    "allow-record-apply",
    "apply-qualified-callee-as-value",
    "drop-lsp-qualified-ctor",
    "drop-lsp-qualified-call-children",
    "negative-control-tighter-than-or",
]

BUILD_JVM_FLAGS = ["-XX:-UsePerfData", "-XX:TieredStopAtLevel=1"]
PROBE_JVM_FLAGS = ["-XX:-UsePerfData", "-XX:+UseSerialGC", "-XX:TieredStopAtLevel=1"]


def fail(msg: str) -> None:
    print(f"FAIL: {msg}", file=sys.stderr, flush=True)
    raise SystemExit(1)


def resolve_jobs() -> int:
    raw = os.environ.get("DAWN_PIPE_CONTRACT_JOBS", "")
    if raw:
        if not raw.isdigit() or int(raw) < 1:
            fail(f"DAWN_PIPE_CONTRACT_JOBS must be a positive integer, got '{raw}'")
        return int(raw)
    try:
        avail = len(os.sched_getaffinity(0))
    except AttributeError:
        avail = os.cpu_count() or 1
    return max(1, min(avail, 4))


def write_driver(path: Path, jar_path: str) -> str:
    flags = " ".join(shlex.quote(f) for f in PROBE_JVM_FLAGS)
    script = (
        "#!/bin/sh\n"
        f"exec {shlex.quote(dawn_java)} {flags} -jar {shlex.quote(jar_path)} \"$@\"\n"
    )
    path.write_text(script, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return str(path)


def run_capture(cmd: list[str], merge_stderr: bool = True) -> tuple[int, str]:
    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT if merge_stderr else subprocess.DEVNULL,
        text=True,
        errors="replace",
    )
    return proc.returncode, proc.stdout.rstrip("\n")


def eval_value_case(compiler: str, name: str, want: str) -> dict[str, bool]:
    _, got = run_capture([compiler, "run", os.path.join(cases, f"{name}.dawn")])
    return {name: got == want}


def eval_order_case(compiler: str) -> dict[str, bool]:
    _, got = run_capture([compiler, "run", os.path.join(cases, "eval_order.dawn")])
    first_line = got.split("\n", 1)[0] if got else ""
    return {
        "eval_trace": got == EVAL_TRACE,
        "eval_callee_first": first_line == "eval callee",
    }


def parse_check_sections(output: str, target_paths: list[str]) -> dict[str, str]:
    by_header = {f"== {p} ==": p for p in target_paths}
    sections: dict[str, list[str]] = {}
    current: str | None = None
    for line in output.splitlines():
        if line in by_header:
            current = by_header[line]
            sections[current] = []
        elif current is not None:
            sections[current].append(line)
    return {p: "\n".join(lines) for p, lines in sections.items()}


def eval_check_cases(compiler: str) -> dict[str, bool]:
    paths = [os.path.join(cases, fname) for _, fname in CHECK_CASES]
    rc, output = run_capture([compiler, "__check", *paths])
    sections = parse_check_sections(output, paths) if rc == 0 else {}
    if rc != 0 or any(p not in sections for p in paths):
        # Fall back per file so any crash or std failure matches serial behavior.
        sections = {}
        for p in paths:
            _, single_out = run_capture([compiler, "__check", p])
            sections[p] = single_out

    named_lines = sections[paths[0]].splitlines()
    or_lines = sections[paths[1]].splitlines()
    member_lines = sections[paths[2]].splitlines()
    record_lines = sections[paths[3]].splitlines()

    named_count = sum(1 for ln in named_lines if ln.startswith("D"))
    or_count = sum(1 for ln in or_lines if "cannot call a value of type Bool" in ln)
    member_count = sum(
        1 for ln in member_lines if "`starts_with` takes 2 argument(s), got 1" in ln
    )
    record_count = sum(1 for ln in record_lines if "must be built with braces" in ln)

    return {
        "named_arg_refused": named_count > 0,
        "or_rhs_message": or_count == 1,
        "module_member": member_count == 1,
        "record_apply": record_count == 2,
    }


def eval_probe_run(compiler: str) -> dict[str, bool]:
    _, got = run_capture([compiler, "run", probe_dir])
    return {"probe_runs": got == "3 3 7 7"}


def eval_hover(compiler: str) -> dict[str, bool]:
    specs = [f"{name}={needle}" for name, needle, _ in HOVER_SPECS]
    _, out = run_capture(
        ["python3", "-B", hover_script, compiler, probe_dir, probe_main, *specs],
        merge_stderr=False,
    )
    got_map: dict[str, str] = {}
    for line in out.splitlines():
        if "\t" in line:
            k, v = line.split("\t", 1)
            got_map[k] = v
    return {name: got_map.get(name, "") == want for name, _, want in HOVER_SPECS}


def eval_fmt(compiler: str, tag: str) -> dict[str, bool]:
    fmt_dir = Path(work) / f"fmt.{tag}"
    fmt_dir.mkdir(parents=True, exist_ok=True)
    once = fmt_dir / "once.dawn"
    twice = fmt_dir / "twice.dawn"
    shutil.copyfile(fmt_fixture, once)
    subprocess.run([compiler, "fmt", str(once)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    shutil.copyfile(once, twice)
    subprocess.run([compiler, "fmt", str(twice)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    same_bytes = once.read_bytes() == twice.read_bytes()
    chk = subprocess.run(
        [compiler, "fmt", "--check", str(once)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return {"fmt_fixpoint": same_bytes and chk.returncode == 0}


def assess_tasks(compiler: str, tag: str) -> list[tuple]:
    tasks: list[tuple] = []
    for name, want in VALUE_CASES:
        tasks.append((eval_value_case, (compiler, name, want)))
    tasks.append((eval_order_case, (compiler,)))
    tasks.append((eval_check_cases, (compiler,)))
    tasks.append((eval_probe_run, (compiler,)))
    tasks.append((eval_hover, (compiler,)))
    tasks.append((eval_fmt, (compiler, tag)))
    return tasks


def build_mutant(mutation: str, jobs: int) -> str:
    mdir = Path(work) / mutation
    mdir.mkdir(parents=True, exist_ok=True)
    if dawnc_bin:
        src_root = mdir / "src"
        cap = subprocess.run(
            [sys.executable, "-B", native_source_tree, str(src_root)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        if cap.returncode != 0:
            sys.stderr.write(cap.stdout)
            fail(f"{mutation} native source capture failed")
        native_entry = cap.stdout.strip()
        mut = subprocess.run(
            ["python3", "-B", mutate_script, mutation, str(src_root)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        if mut.returncode != 0:
            sys.stderr.write(mut.stdout)
            fail(f"{mutation} mutation failed to apply")
        cdir = mdir / "c"
        cdir.mkdir(parents=True, exist_ok=True)
        em = subprocess.run(
            [dawnc_bin, "emitc", native_entry, "--split", str(cdir)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        if em.returncode != 0:
            sys.stderr.write(em.stdout)
            fail(f"{mutation} mutant did not emit C")
        out_bin = str(mdir / "dawn")
        cache_dir = Path(work) / "mutant-o2-cache"
        rt_obj = Path(work) / "dawn_rt_o2.o"
        bld = subprocess.run(
            [
                sys.executable, "-B", cc_units,
                "--opt", "O2",
                "--cache-dir", str(cache_dir),
                "--rt-obj", str(rt_obj),
                "--jobs", "1",
                "--runtime", os.path.join(root, "runtime", "c"),
                "-o", out_bin, str(cdir),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        if bld.returncode != 0:
            sys.stderr.write(bld.stdout)
            fail(f"{mutation} mutant did not compile")
        ver = subprocess.run(
            [out_bin, "--version"],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        if ver.returncode != 0:
            sys.stderr.write(ver.stdout)
            fail(f"{mutation} mutant compiled but could not run")
        shutil.rmtree(src_root, ignore_errors=True)
        shutil.rmtree(cdir, ignore_errors=True)
        return out_bin

    shutil.copytree(selfhost_dir, mdir / "selfhost")
    os.symlink(packages_dir, mdir / "packages")
    os.symlink(plan_dir, mdir / "compiler-plan")

    mut = subprocess.run(
        ["python3", "-B", mutate_script, mutation, str(mdir)],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
    )
    if mut.returncode != 0:
        sys.stderr.write(mut.stdout)
        fail(f"{mutation} mutation failed to apply")

    jar_out = str(mdir / "compiler.jar")
    if not custom_dawn and dawn_jar:
        build_cmd = [dawn_java, *BUILD_JVM_FLAGS, "-jar", dawn_jar, "build", str(mdir / "selfhost"), "-o", jar_out]
    else:
        build_cmd = [dawn_bin, "build", str(mdir / "selfhost"), "-o", jar_out]

    bld = subprocess.run(
        build_cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
    )
    if bld.returncode != 0:
        sys.stderr.write(bld.stdout)
        fail(f"{mutation} mutant did not compile")

    ver = subprocess.run(
        [dawn_java, *PROBE_JVM_FLAGS, "-jar", jar_out, "--version"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
    )
    if ver.returncode != 0:
        sys.stderr.write(ver.stdout)
        fail(f"{mutation} mutant compiled but could not run")

    # Free the copied selfhost source tree once the mutant JAR is built.
    shutil.rmtree(mdir / "selfhost", ignore_errors=True)
    return write_driver(mdir / "dawn", jar_out)


def check_negative_control(compiler: str, mutation: str) -> None:
    rc, out = run_capture([compiler, "__check", os.path.join(cases, "nullary.dawn")])
    if rc == 0:
        sys.stderr.write(out + ("\n" if out else ""))
        fail(f"{mutation}: the negative control compiled a program after all")
    if "module `std/cursor` does not parse" not in out:
        sys.stderr.write(out + ("\n" if out else ""))
        fail(f"{mutation}: the negative control failed for another reason")


def main() -> None:
    jobs = resolve_jobs()
    if dawnc_bin:
        baseline_compiler = dawnc_bin
    elif not custom_dawn and dawn_jar:
        baseline_compiler = write_driver(Path(work) / "baseline-dawn", dawn_jar)
    else:
        baseline_compiler = dawn_bin

    # ---- the real compiler ------------------------------------------------
    baseline_results: dict[str, bool] = {}
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        futs = [pool.submit(fn, *args) for fn, args in assess_tasks(baseline_compiler, "baseline")]
        for fut in futs:
            baseline_results.update(fut.result())

    for name in ASSERTION_ORDER:
        if not baseline_results.get(name, False):
            fail(f"{name}: the real compiler does not satisfy its own contract")
    for name in ASSERTION_ORDER:
        print(f"OK   {name}", flush=True)

    if not recording:
        val = subprocess.run(["python3", "-B", matrix_script, "--validate", record])
        if val.returncode != 0:
            raise SystemExit(val.returncode)

    print("PASS  the pipe inserts an argument into whatever call the right side is", flush=True)

    # ---- select mutants ---------------------------------------------------
    selected: list[str] = []
    for n, mutation in enumerate(MUTANTS):
        if only:
            if mutation == only:
                selected.append(mutation)
            continue
        if recording or (n % shard_n == shard_i - 1):
            selected.append(mutation)

    if dawnc_bin and selected:
        rt_obj = Path(work) / "dawn_rt_o2.o"
        (Path(work) / "mutant-o2-cache").mkdir(parents=True, exist_ok=True)
        rt_bld = subprocess.run(
            [
                sys.executable, "-B", cc_units,
                "--opt", "O2",
                "--runtime", os.path.join(root, "runtime", "c"),
                "--compile-rt-obj", str(rt_obj),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        if rt_bld.returncode != 0:
            sys.stderr.write(rt_bld.stdout)
            fail("failed to precompile dawn_rt.o for mutant builds")

    # ---- build & assess mutants through one shared bounded worker pool ----
    mutant_results: dict[str, dict[str, bool]] = {m: {} for m in selected}
    nc_ok: dict[str, bool] = {}
    in_flight: dict = {}

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        pending_builds = list(selected)
        pending_probes: list[tuple[str, str, object, tuple]] = []

        def submit_next() -> None:
            while len(in_flight) < jobs:
                if pending_builds:
                    m = pending_builds.pop(0)
                    in_flight[pool.submit(build_mutant, m, jobs)] = ("build", m)
                elif pending_probes:
                    kind, m, fn, args = pending_probes.pop(0)
                    in_flight[pool.submit(fn, *args)] = (kind, m)
                else:
                    break

        submit_next()
        while in_flight:
            done, _ = wait(in_flight.keys(), return_when=FIRST_COMPLETED)
            for fut in done:
                kind, m = in_flight.pop(fut)
                res = fut.result()
                if kind == "build":
                    driver = res
                    for fn, args in assess_tasks(driver, m):
                        pending_probes.append(("probe", m, fn, args))
                    if m == "negative-control-tighter-than-or":
                        pending_probes.append(("nc", m, check_negative_control, (driver, m)))
                elif kind == "probe":
                    mutant_results[m].update(res)
                elif kind == "nc":
                    nc_ok[m] = True
            submit_next()

    # ---- emit observed red sets and reports in declaration order ----------
    observed_lines: list[str] = []
    for mutation in selected:
        res = mutant_results[mutation]
        reds = [name for name in ASSERTION_ORDER if not res.get(name, False)]
        for name in reds:
            observed_lines.append(f"red\t{mutation}\t{name}\n")

        if mutation == "negative-control-tighter-than-or":
            if not nc_ok.get(mutation, False):
                fail(f"{mutation}: negative control check did not complete")
            print(
                f"NOTE  {mutation} builds and runs, but compiles nothing: recorded, not counted",
                flush=True,
            )
            continue

        if not reds:
            fail(f"{mutation}: compiled, but reddens nothing at all")
        print(
            f"PASS  {mutation} compiles, then reddens {len(reds)} assertion(s)",
            flush=True,
        )

    Path(observed_path).write_text("".join(observed_lines), encoding="utf-8")

    if recording:
        rec = subprocess.run(["python3", "-B", matrix_script, "--record", observed_path, record])
        if rec.returncode != 0:
            raise SystemExit(rec.returncode)

    chk = subprocess.run(["python3", "-B", matrix_script, "--check", observed_path, record])
    if chk.returncode != 0:
        raise SystemExit(chk.returncode)

    print(f"OK: {len(selected)} mutant(s) of {len(MUTANTS)}, each red set as recorded", flush=True)


if __name__ == "__main__":
    main()
PY
