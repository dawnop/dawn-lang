#!/usr/bin/env bash
# The list-literal element forms' negative control (spec §4.11).
#
#   ./scripts/list-elems-contract/run.sh                  # everything
#   ./scripts/list-elems-contract/run.sh --dawnc <native dawnc>
#   ./scripts/list-elems-contract/run.sh --only cond-body-loses-expectation
#   ./scripts/list-elems-contract/run.sh --record         # re-record matrix.txt
#
# `..xs` and an else-less `if` are pinned as *behaviour* by three corpora
# already: grammar-corpus/accept/list_elems.dawn parses them,
# checker-corpus/cases/list_elems{,_bad}.dawn types them and records every
# diagnostic, and spike-native/list_elems.dawn runs them through both backends
# under AddressSanitizer. What none of those pins is that each rule is held by
# exactly one sentence of the implementation, and that property rots silently:
# a corpus of accepted programs stays green when a rule is deleted, as long as
# the programs still compile.
#
# The load-bearing one is the expectation push-down. `[text(s)]` cannot be
# typed when `text`'s type parameter appears only in its return type;
# `[header, if c { text(s) }]` can, because a sibling settled the element type
# and it reached into the body. Every accepted program in the corpora would go
# on compiling if that push-down were deleted -- they would simply be the
# programs that never needed it. `cond-body-loses-expectation` is the mutant
# that makes the difference observable, and it is the reason this directory
# exists.
#
# Structure copied from scripts/pipe-contract (the precedent gate-map's own
# mutant matrix cites), reduced to what one compiler build per sentence needs.
#
# Performance notes (no assertions, mutants, or controls weakened):
# - Warm ./bin/dawn once and resolve its exact JDK via DAWN_LAUNCHER_PRINT_JAVA
#   when DAWN_BIN is not overridden, avoiding repeated full-tree stamp walks.
# - Run concurrent mutant compiler builds with -XX:TieredStopAtLevel=1
#   (byte-identical JAR output with lower C2 thread contention) and run
#   short-lived check/run compiler drivers with -XX:+UseSerialGC
#   -XX:TieredStopAtLevel=1 while preserving -Xss512m -Xmx2g. `dawn run` still
#   spawns a fresh child JVM with default runtime flags for user bytecode.
# - Batch all 9 REFUSE/ACCEPT check fixtures into one `__check --std` call per
#   compiler, falling back to per-file `check --std` on any non-zero exit or
#   missing target header so per-file diagnostic attribution stays exact.
# - Schedule baseline probes, mutant builds, and mutant probes through one
#   bounded worker pool (default min(sched_affinity, 4), overridable via
#   DAWN_LIST_ELEMS_JOBS) while emitting stdout and observed.txt in declaration
#   order.
set -euo pipefail

# JAR build or JVM artifact oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/list-elems-contract"
cases="$here/cases"
work=$(mktemp -d "${TMPDIR:-/tmp}/list-elems-contract.XXXXXX")
trap 'rm -rf "$work"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mode=check
only=""
dawnc="${DAWNC_BIN:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --record) mode=record; shift ;;
    --only)
      [ $# -ge 2 ] || { echo "usage: run.sh [--record] [--only <mutant>] [--dawnc <native dawnc>]" >&2; exit 2; }
      only="$2"
      shift 2
      ;;
    --dawnc)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "usage: run.sh [--record] [--only <mutant>] [--dawnc <native dawnc>]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: run.sh [--record] [--only <mutant>] [--dawnc <native dawnc>]" >&2; exit 2; }
      shift
      ;;
    *) fail "unknown argument: $1" ;;
  esac
done

custom_dawn=0
if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
  custom_dawn=1
  dawn="$dawnc"
else
  if [ -n "${DAWN_BIN:-}" ]; then
    custom_dawn=1
  fi
  dawn=${DAWN_BIN:-"$root/bin/dawn"}
  case "$dawn" in /*) ;; *) dawn="$root/$dawn" ;; esac
fi

if [ -n "${DAWN_LIST_ELEMS_JOBS:-}" ]; then
  case "$DAWN_LIST_ELEMS_JOBS" in
    *[!0-9]*|0)
      fail "DAWN_LIST_ELEMS_JOBS must be a positive integer, got '$DAWN_LIST_ELEMS_JOBS'"
      ;;
  esac
fi

python3 "$here/matrix.py" --selftest
python3 "$here/matrix.py" --validate "$here/matrix.txt"

"$dawn" --version > /dev/null

dawn_java=
dawn_jar=
if [ -z "$dawnc" ]; then
  if [ "$custom_dawn" -eq 0 ] && [ -f "$root/build/dawn-selfhost.jar" ]; then
    dawn_java=$(DAWN_LAUNCHER_PRINT_JAVA=1 "$dawn")
    dawn_jar="$root/build/dawn-selfhost.jar"
  else
    dawn_java=$(command -v java)
  fi
fi

# Keep explicit references to helper scripts and inputs visible here for static
# gate dependency tracing without passing bare `$here`.
matrix_script="$here/matrix.py"
matrix_record="$here/matrix.txt"
mutate_script="$here/mutate.py"
std_dir="$root/std"
selfhost_dir="$root/selfhost"
packages_dir="$root/packages"
plan_dir="$root/compiler-plan"
runtime_c_dir="$root/runtime/c"
observed="$work/observed.txt"

python3 -B - \
  "$cases" "$work" "$observed" "$mode" "$only" \
  "$dawn" "$dawn_java" "$dawn_jar" "$custom_dawn" \
  "$matrix_script" "$matrix_record" "$mutate_script" \
  "$std_dir" "$selfhost_dir" "$packages_dir" "$plan_dir" \
  "$dawnc" "$runtime_c_dir" <<'PY'
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import subprocess
import sys

(
    cases,
    work,
    observed_path,
    mode,
    only,
    dawn_bin,
    dawn_java,
    dawn_jar,
    custom_dawn_str,
    matrix_script,
    matrix_record,
    mutate_script,
    std_dir,
    selfhost_dir,
    packages_dir,
    plan_dir,
    dawnc_bin,
    runtime_c_dir,
) = sys.argv[1:19]

custom_dawn = custom_dawn_str == "1"
native_mode = bool(dawnc_bin)

CONTROL = "plain_literal_unmoved"

REFUSE = [
    "spread_item_type_joins",
    "spread_operand_must_be_list",
    "cond_condition_is_bool",
]
ACCEPT = [
    "spread_operand_gets_expectation",
    "spread_defers_to_second_round",
    "cond_body_gets_expectation",
    "cond_arm_settles_later_arms",
    "cond_defers_to_second_round",
    "else_if_chain_compiles",
]
RUN = [
    "cond_false_contributes_nothing",
    "else_if_chain_picks_first_true",
    CONTROL,
]

ASSERTION_ORDER = REFUSE + ACCEPT + RUN

ALL_MUTANTS = [
    "spread-item-type-not-joined",
    "spread-operand-list-check-dropped",
    "spread-operand-loses-expectation",
    "cond-body-loses-expectation",
    "cond-arm-does-not-settle-later-arms",
    "cond-condition-unchecked",
    "needs-expected-blind-to-spread",
    "needs-expected-blind-to-cond",
    "else-if-chain-truncated",
    "cond-always-contributes",
]

BUILD_JVM_FLAGS = ["-XX:-UsePerfData", "-XX:TieredStopAtLevel=1"]
PROBE_JVM_FLAGS = [
    "-XX:-UsePerfData",
    "-XX:+UseSerialGC",
    "-XX:TieredStopAtLevel=1",
    "-Xss512m",
    "-Xmx2g",
]
VERSION_RE = re.compile(r"^dawnc [^\s]" if native_mode else r"^dawn [^\s]", re.MULTILINE)
RT_OBJ = str(Path(work) / "dawn_rt_o0.o")


def strip_java_deps(manifest: Path) -> None:
    out: list[str] = []
    skipping = False
    for line in manifest.read_text(encoding="utf-8").splitlines(True):
        s = line.strip()
        if s.startswith("["):
            skipping = (s == "[java-deps]")
        if not skipping:
            out.append(line)
    manifest.write_text("".join(out), encoding="utf-8")


def precompile_rt() -> None:
    cc = os.environ.get("CC") or "cc"
    flags = [
        "-std=c11", "-Wno-parentheses-equality", "-O0", "-fwrapv", "-fexceptions",
        "-fno-strict-aliasing", "-ffp-contract=off", "-pthread",
        "-I", runtime_c_dir,
    ]
    res = subprocess.run(
        [cc, *flags, "-c", os.path.join(runtime_c_dir, "dawn_rt.c"), "-o", RT_OBJ],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
    )
    if res.returncode != 0:
        sys.stderr.write(res.stdout)
        fail("could not precompile runtime/c/dawn_rt.c")


def fail(msg: str) -> None:
    print(f"FAIL: {msg}", file=sys.stderr, flush=True)
    raise SystemExit(1)


def resolve_jobs() -> int:
    raw = os.environ.get("DAWN_LIST_ELEMS_JOBS", "")
    if raw:
        if not raw.isdigit() or int(raw) < 1:
            fail(f"DAWN_LIST_ELEMS_JOBS must be a positive integer, got '{raw}'")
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


def parse_check_sections(output: str, target_paths: list[str]) -> dict[str, list[str]]:
    by_header = {f"== {p} ==": p for p in target_paths}
    sections: dict[str, list[str]] = {}
    current: str | None = None
    for line in output.splitlines():
        if line in by_header:
            current = by_header[line]
            sections[current] = []
        elif current is not None:
            sections[current].append(line)
    return sections


def eval_check_batch(compiler: str) -> dict[str, bool]:
    check_names = REFUSE + ACCEPT
    paths = [os.path.join(cases, f"{name}.dawn") for name in check_names]
    proc = subprocess.run(
        [compiler, "__check", "--std", std_dir, *paths],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
    )
    sections = parse_check_sections(proc.stdout, paths) if proc.returncode == 0 else {}
    if proc.returncode == 0 and all(p in sections for p in paths):
        results: dict[str, bool] = {}
        for name, p in zip(check_names, paths):
            has_diag = any(ln.startswith("D\t") for ln in sections[p])
            if name in REFUSE:
                results[name] = has_diag
            else:
                results[name] = not has_diag
        return results

    # Fall back per file with `check --std` on any non-zero exit or missing section
    # so diagnostic attribution and failure handling match serial behavior exactly.
    results = {}
    for name, p in zip(check_names, paths):
        single = subprocess.run(
            [compiler, "check", "--std", std_dir, p],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if name in REFUSE:
            results[name] = single.returncode != 0
        else:
            results[name] = single.returncode == 0
    return results


def eval_run_case(compiler: str, name: str) -> dict[str, bool]:
    src = os.path.join(cases, f"{name}.dawn")
    expect = Path(cases) / f"{name}.expect"
    cmd = [compiler, "run", "-O0", "--std", std_dir, src] if native_mode else [compiler, "run", "--std", std_dir, src]
    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    ok = proc.returncode == 0 and proc.stdout == expect.read_bytes()
    return {name: ok}


def assess_tasks(compiler: str) -> list[tuple]:
    tasks: list[tuple] = [(eval_check_batch, (compiler,))]
    for name in RUN:
        tasks.append((eval_run_case, (compiler, name)))
    return tasks


def build_mutant(mutation: str) -> str:
    mdir = Path(work) / mutation
    mdir.mkdir(parents=True, exist_ok=True)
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

    if native_mode:
        strip_java_deps(mdir / "selfhost/dawn.toml")
        units_dir = mdir / "units"
        emit = subprocess.run(
            [dawnc_bin, "emitc", str(mdir / "selfhost/src/nmain.dawn"), "--split", str(units_dir), "--std", std_dir],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        if emit.returncode != 0:
            tail = "\n".join(emit.stdout.splitlines()[-30:])
            if tail:
                sys.stderr.write(tail + "\n")
            fail(f"{mutation} mutant did not emit C")
        cc = os.environ.get("CC") or "cc"
        srcs = sorted(units_dir.glob("tu*.c"))
        if not srcs:
            srcs = [units_dir / "main.c"]
        flags = [
            "-std=c11", "-Wno-parentheses-equality", "-O0", "-fwrapv", "-fexceptions",
            "-fno-strict-aliasing", "-ffp-contract=off", "-pthread",
            "-I", str(units_dir), "-I", runtime_c_dir,
        ]
        driver = str(mdir / "dawn")
        objdir = mdir / "objs"
        objdir.mkdir()
        objs: list[str] = []
        for idx, src in enumerate(srcs):
            obj = str(objdir / f"{idx:03d}.o")
            res = subprocess.run(
                [cc, *flags, "-c", str(src), "-o", obj],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                errors="replace",
            )
            if res.returncode != 0:
                sys.stderr.write(res.stdout)
                fail(f"{mutation} mutant C compile failed")
            objs.append(obj)
        objs.append(RT_OBJ)
        link = subprocess.run(
            [cc, *flags, "-o", driver, *objs, "-lm"],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        if link.returncode != 0:
            sys.stderr.write(link.stdout)
            fail(f"{mutation} mutant C link failed")
        shutil.rmtree(units_dir, ignore_errors=True)
        shutil.rmtree(objdir, ignore_errors=True)
    else:
        jar_out = str(mdir / "compiler.jar")
        if not custom_dawn and dawn_jar:
            build_cmd = [
                dawn_java,
                *BUILD_JVM_FLAGS,
                "-jar",
                dawn_jar,
                "build",
                str(mdir / "selfhost"),
                "-o",
                jar_out,
            ]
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
            tail = "\n".join(bld.stdout.splitlines()[-30:])
            if tail:
                sys.stderr.write(tail + "\n")
            fail(f"{mutation} mutant did not compile")

        driver = write_driver(mdir / "dawn", jar_out)
    ver = subprocess.run(
        [driver, "--version"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
    )
    if ver.returncode != 0:
        sys.stderr.write(ver.stdout)
        fail(f"{mutation} mutant compiled but --version exited nonzero")
    if not VERSION_RE.search(ver.stdout):
        fail(f"{mutation} mutant --version did not print a dawn version line")

    shutil.rmtree(mdir / "selfhost", ignore_errors=True)
    return driver


def main() -> None:
    if only:
        if only not in ALL_MUTANTS:
            fail(f"--only names no mutant: {only}")
        selected = [only]
    else:
        selected = list(ALL_MUTANTS)

    jobs = resolve_jobs()
    if native_mode:
        precompile_rt()
        baseline_compiler = dawnc_bin
    elif not custom_dawn and dawn_jar:
        baseline_compiler = write_driver(Path(work) / "baseline-dawn", dawn_jar)
    else:
        baseline_compiler = dawn_bin

    # ---- baseline contract ------------------------------------------------
    baseline_results: dict[str, bool] = {}
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        futs = [pool.submit(fn, *args) for fn, args in assess_tasks(baseline_compiler)]
        for fut in futs:
            baseline_results.update(fut.result())

    for name in ASSERTION_ORDER:
        if not baseline_results.get(name, False):
            fail(f"{name}: the real compiler does not satisfy the contract")
    for name in ASSERTION_ORDER:
        print(f"OK   {name}", flush=True)

    # ---- build & assess mutants through one shared bounded worker pool ----
    mutant_results: dict[str, dict[str, bool]] = {m: {} for m in selected}
    in_flight: dict = {}

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        pending_builds = list(selected)
        pending_probes: list[tuple[str, object, tuple]] = []

        def submit_next() -> None:
            while len(in_flight) < jobs:
                if pending_builds:
                    m = pending_builds.pop(0)
                    in_flight[pool.submit(build_mutant, m)] = ("build", m)
                elif pending_probes:
                    m, fn, args = pending_probes.pop(0)
                    in_flight[pool.submit(fn, *args)] = ("probe", m)
                else:
                    break

        submit_next()
        while in_flight:
            done, _ = wait(in_flight.keys(), return_when=FIRST_COMPLETED)
            for fut in done:
                kind, m = in_flight.pop(fut)
                res = fut.result()
                if kind == "build":
                    for fn, args in assess_tasks(res):
                        pending_probes.append((m, fn, args))
                else:
                    mutant_results[m].update(res)
            submit_next()

    # ---- emit observed red sets and reports in declaration order ----------
    observed_lines: list[str] = []
    control_hits: list[str] = []
    for mutation in selected:
        res = mutant_results[mutation]
        reds = [name for name in ASSERTION_ORDER if not res.get(name, False)]
        for name in reds:
            line = f"red\t{mutation}\t{name}\n"
            observed_lines.append(line)
            if name == CONTROL:
                control_hits.append(line)
        if not reds:
            fail(f"{mutation}: compiled, but reddens nothing at all")
        print(f"MUT  {mutation} reddens {len(reds)} assertion(s)", flush=True)

    Path(observed_path).write_text("".join(observed_lines), encoding="utf-8")

    if control_hits:
        sys.stderr.write("".join(control_hits))
        fail(f"a mutant reddened the control assertion {CONTROL}")

    if mode == "record":
        if only:
            fail("--record needs every mutant in one run; drop --only")
        rec = subprocess.run(["python3", "-B", matrix_script, "--record", observed_path, matrix_record])
        raise SystemExit(rec.returncode)

    chk = subprocess.run(["python3", "-B", matrix_script, "--check", observed_path, matrix_record])
    if chk.returncode != 0:
        raise SystemExit(chk.returncode)

    print(f"list element contract ok ({len(selected)} mutant(s))", flush=True)


if __name__ == "__main__":
    main()
PY
