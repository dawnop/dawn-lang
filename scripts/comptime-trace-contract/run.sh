#!/usr/bin/env bash
# Keep comptime failures structured until the diagnostic boundary.
#
# The public leg checks the rendered call shapes and nearest-frame cap. Four
# source mutants then compile and execute a private copy of selfhost: each must
# fail the unit test that owns the rule, rather than merely stop compiling.
#
#   ./scripts/comptime-trace-contract/run.sh                    # everything
#   ./scripts/comptime-trace-contract/run.sh --dawnc <native dawnc>
#   ./scripts/comptime-trace-contract/run.sh --only remove-frame-cap
#
# Performance notes (zero test pruning or semantic weakening):
# - Warm ./bin/dawn once and resolve its exact JDK via DAWN_LAUNCHER_PRINT_JAVA
#   when DAWN_BIN is not overridden, avoiding repeated full-tree stamp walks.
# - Run the 4 independent selfhost mutant builds and full test suites in
#   parallel through a bounded worker pool (default min(sched_affinity, 4),
#   overridable via DAWN_COMPTIME_TRACE_JOBS), isolating each mutant's
#   `/tmp/dawn-selfhost-*` test scratch prefix and TMPDIR so concurrent runs
#   cannot race on shared paths or leave files in /tmp.
# - Use -XX:TieredStopAtLevel=1 on the compiler driver JVM to avoid C2 thread
#   contention during concurrent selfhost compilations; `dawn test` still spawns
#   each mutant's `dawn$TestMain` in a fresh child JVM with default runtime flags.
set -euo pipefail

# JVM CLI regression oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/comptime-trace-contract"
work=$(mktemp -d "${TMPDIR:-/tmp}/comptime-trace-contract.XXXXXX")
trap 'rm -rf "$work"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

only=""
dawnc="${DAWNC_BIN:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --only)
      shift
      [ $# -gt 0 ] || fail "--only needs a mutant name"
      only=$1
      shift
      ;;
    --dawnc)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "usage: run.sh [--only <mutant>] [--dawnc <native dawnc>]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: run.sh [--only <mutant>] [--dawnc <native dawnc>]" >&2; exit 2; }
      shift
      ;;
    *)
      fail "unknown argument: $1"
      ;;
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

if [ -n "${DAWN_COMPTIME_TRACE_JOBS:-}" ]; then
  case "$DAWN_COMPTIME_TRACE_JOBS" in
    *[!0-9]*|0)
      fail "DAWN_COMPTIME_TRACE_JOBS must be a positive integer, got '$DAWN_COMPTIME_TRACE_JOBS'"
      ;;
  esac
fi

require() {
  local needle=$1 file=$2
  grep -Fq "$needle" "$file" || fail "missing diagnostic text: $needle"
}

# Warm the launcher once so build/dawn-selfhost.jar is current before workers start.
"$dawn" --version > /dev/null

dawn_java=
dawn_jar=
if [ -z "$dawnc" ] && [ "$custom_dawn" -eq 0 ] && [ -f "$root/build/dawn-selfhost.jar" ]; then
  dawn_java=$(DAWN_LAUNCHER_PRINT_JAVA=1 "$dawn")
  dawn_jar="$root/build/dawn-selfhost.jar"
fi

# The budget is a knob, not a claim: it has to land the FUEL const's failure
# with the lambda `map` calls on top of the chain, and how many steps that
# takes depends on what the interpreter does per call. It was 200 until a
# function value gained its hidden evidence slot -- the pack a dynamic call
# builds is evaluated like any other argument, so the walk cost a few more
# steps and stopped one frame short of the lambda at 200 -- then 208.
#
# 206 since the evidence semantics flipped, and *down* rather than up, which is
# worth the sentence because the guess was that reads would make it climb. They
# do not here: `trace.dawn:6` is `map(range(0, 100), x => x + 1)`, a pure row
# with no ground atom to look up and no environment to forward, so the pack is
# the empty one and nothing walks it. What moved is that the pack is now built
# by the checker and arrives as a lowered argument rather than being assembled
# in `lower.ev_pack`, and the interpreter counts the two differently.
#
# 204 since `xs ++ [x]` lowers to one `list_push` intrinsic: the per-element
# append inside `map_go` was two evaluated nodes (the one-element list, then
# the concat) and is now one, so the same chain fits in slightly less fuel.
# Measured, not reasoned: the window that satisfies every needle below is
# 203-205, and this is its middle.
cp "$here/trace.dawn" "$work/trace.dawn"
if [ -n "$dawnc" ]; then
  if "$dawnc" run -O0 --std "$root/std" --comptime-fuel=204 "$work/trace.dawn" > "$work/trace.out" 2>&1; then
    fail "the diagnostic fixture unexpectedly compiled"
  fi
elif [ "$custom_dawn" -eq 0 ] && [ -n "$dawn_jar" ]; then
  if "$dawn_java" -XX:-UsePerfData -XX:+UseSerialGC -XX:TieredStopAtLevel=1 \
      -jar "$dawn_jar" run --comptime-fuel=204 "$work/trace.dawn" > "$work/trace.out" 2>&1; then
    fail "the diagnostic fixture unexpectedly compiled"
  fi
else
  if "$dawn" run --comptime-fuel=204 "$work/trace.dawn" > "$work/trace.out" 2>&1; then
    fail "the diagnostic fixture unexpectedly compiled"
  fi
fi

require 'raise it with --comptime-fuel, or simplify the computation' "$work/trace.out"
require 'at direct `std/list.map_go`' "$work/trace.out"
require 'at direct `std/list.map`' "$work/trace.out"
require 'at direct `trace.fuel_outer`' "$work/trace.out"
require 'at default `trace::Defaulted#' "$work/trace.out"
require 'at impl `trace::Required#' "$work/trace.out"
require 'at dynamic `trace.lambda$1`' "$work/trace.out"
require 'at direct `trace.dyn_boom`' "$work/trace.out"
require '  ... outer calls omitted' "$work/trace.out"
require '5 errors' "$work/trace.out"

python3 - "$work/trace.out" <<'PY'
from pathlib import Path
import sys

text = Path(sys.argv[1]).read_text()
actionable = "raise it with --comptime-fuel, or simplify the computation"
chain = "comptime call chain (innermost first):"
if text.index(actionable) > text.index(chain):
    raise SystemExit("FAIL: actionable hint no longer precedes the call chain")

frames = [
    line.removeprefix("  at direct `trace.").removesuffix("`")
    for line in text.splitlines()
    if line.startswith("  at direct `trace.limit_")
]
expected = [f"limit_{index:02d}" for index in range(19, 3, -1)]
if frames != expected:
    raise SystemExit(f"FAIL: nearest-frame window changed: {frames!r}")
PY
echo "PASS  comptime diagnostics preserve hints and bounded call identities"

cp -R "$root/compiler-plan" "$work/compiler-plan"
ln -s "$root/packages" "$work/packages"

selfhost_dir="$root/selfhost"
std_dir="$root/std"

python3 -B - \
  "$selfhost_dir" "$work" "$dawn" "$dawn_java" "$dawn_jar" "$custom_dawn" "$only" "$dawnc" "$std_dir" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
import sys

(
    selfhost_dir,
    work,
    dawn_bin,
    dawn_java,
    dawn_jar,
    custom_dawn_str,
    only,
    dawnc_bin,
    std_dir,
) = sys.argv[1:10]

custom_dawn = custom_dawn_str == "1"
native_mode = bool(dawnc_bin)

MUTANTS = [
    (
        "overwrite-direct-hint",
        "a standard helper keeps the fuel hint beside its inner and outer frames",
    ),
    (
        "omit-default-frame",
        "dynamic, impl, and default failures each carry their real frame",
    ),
    (
        "omit-impl-frame",
        "dynamic, impl, and default failures each carry their real frame",
    ),
    (
        "remove-frame-cap",
        "comptime call chains retain the nearest sixteen frames",
    ),
]

SCRATCH_FILES = [
    "src/lsp/server.dawn",
    "src/driver/analyze.dawn",
    "src/driver/stdlib.dawn",
    "src/doc.dawn",
]


def fail(msg: str) -> None:
    print(f"FAIL: {msg}", file=sys.stderr, flush=True)
    raise SystemExit(1)


def resolve_jobs() -> int:
    raw = os.environ.get("DAWN_COMPTIME_TRACE_JOBS", "")
    if raw:
        if not raw.isdigit() or int(raw) < 1:
            fail(f"DAWN_COMPTIME_TRACE_JOBS must be a positive integer, got '{raw}'")
        return int(raw)
    try:
        avail = len(os.sched_getaffinity(0))
    except AttributeError:
        avail = os.cpu_count() or 1
    return max(1, min(avail, 4))


def mutate_interp(name: str, path: Path) -> None:
    text = path.read_text(encoding="utf-8")

    def replace_once(old: str, new: str) -> None:
        nonlocal text
        count = text.count(old)
        if count != 1:
            raise SystemExit(f"mutation anchor occurs {count} times: {old!r}")
        text = text.replace(old, new)

    if name == "overwrite-direct-hint":
        start = text.index("fn call_named(")
        end = text.index("# ---- intrinsics", start)
        section = text[start:end]
        old = "      call_cfun(icx, st1, env, cf, frame, no_caps, args)"
        new = """      match call_cfun(icx, st1, env, cf, frame, no_caps, args) {
        Ok(value) -> Ok(value)
        Err(err) -> {
          let (st2, env2, ctl) = err
          match ctl {
            KErr(failure) -> Err((st2, env2, KErr(CtFailure {
              ..failure,
              hint = "raised inside the standard library function `" ++ name ++ "`"
            })))
            _ -> Err(err)
          }
        }
      }"""
        if section.count(old) != 1:
            raise SystemExit("call_named mutation anchor drifted")
        text = text[:start] + section.replace(old, new) + text[end:]
    elif name == "omit-default-frame":
        replace_once(
            "  let frame = FDefault(owner, trait_frame_name(icx, tid), tid, method)",
            "  let frame = FDirect(owner, method)",
        )
    elif name == "omit-impl-frame":
        replace_once(
            "  let frame = FImpl(owner, trait_frame_name(icx, tid), tid, ty_key(subject), m)",
            "  let frame = FDirect(owner, m)",
        )
    elif name == "remove-frame-cap":
        replace_once(
            "const MAX_FAILURE_FRAMES: Int = 16",
            "const MAX_FAILURE_FRAMES: Int = 100000",
        )
    else:
        raise SystemExit(f"unknown mutation: {name}")

    path.write_text(text, encoding="utf-8")


def isolate_scratch_paths(mutant_dir: Path, scratch_root: Path) -> None:
    prefix = f'"{scratch_root}/dawn-selfhost-'
    for rel in SCRATCH_FILES:
        p = mutant_dir / rel
        text = p.read_text(encoding="utf-8")
        if '"/tmp/dawn-selfhost-' in text:
            p.write_text(text.replace('"/tmp/dawn-selfhost-', prefix), encoding="utf-8")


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


def run_mutant(name: str, expected: str) -> tuple[str, int, str]:
    mdir = Path(work) / f"mutant-{name}"
    scratch = Path(work) / f"tmp-{name}"
    scratch.mkdir(parents=True, exist_ok=True)
    shutil.copytree(selfhost_dir, mdir)
    mutate_interp(name, mdir / "src/ir/interp.dawn")
    isolate_scratch_paths(mdir, scratch)

    env = os.environ.copy()
    env["TMPDIR"] = str(scratch)

    if native_mode:
        strip_java_deps(mdir / "dawn.toml")
        cmd = [dawnc_bin, "test", "-O0", "--std", std_dir, str(mdir / "src/ir/interp_test.dawn")]
    elif not custom_dawn and dawn_jar:
        cmd = [
            dawn_java,
            "-XX:-UsePerfData",
            "-XX:TieredStopAtLevel=1",
            f"-Djava.io.tmpdir={scratch}",
            "-jar",
            dawn_jar,
            "test",
            str(mdir),
        ]
    else:
        cmd = [dawn_bin, "test", str(mdir)]

    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
        env=env,
    )
    shutil.rmtree(mdir, ignore_errors=True)
    shutil.rmtree(scratch, ignore_errors=True)
    return name, proc.returncode, proc.stdout


def main() -> None:
    if only:
        selected = [(n, e) for n, e in MUTANTS if n == only]
        if not selected:
            fail(f"--only names no mutant: {only}")
    else:
        selected = list(MUTANTS)

    jobs = min(resolve_jobs(), len(selected))
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        futs = [(name, expected, pool.submit(run_mutant, name, expected)) for name, expected in selected]
        for name, expected, fut in futs:
            _, rc, out = fut.result()
            if rc == 0:
                fail(f"{name} mutant stayed green")
            failed_expected = any(
                ln.startswith("FAIL  ") and expected in ln for ln in out.splitlines()
            )
            if not failed_expected:
                sys.stderr.write(out)
                fail(f"{name} mutant missed its intended selfhost test")
            print(f"PASS  {name} mutant turns its comptime trace test red", flush=True)


if __name__ == "__main__":
    main()
PY
