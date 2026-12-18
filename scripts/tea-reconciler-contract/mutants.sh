#!/usr/bin/env bash
# The negative control for the tea reconciler contract.
#
#   ./scripts/tea-reconciler-contract/mutants.sh
#
# A differential that is green over 484 pairs proves nothing unless a wrong
# reconciler would have turned it red, and that is not hypothetical here: the
# `setself-keeps-donor-kids` mutant below survived the first version of the
# corpus, because every in-place update in it happened to be followed only by
# idempotent `Replace` patches. The corpus grew a pair to kill it. Nothing but a
# mutant would have said so.
#
# Each mutant breaks one production line and the run must fail. A mutant that
# stays green is a hole in the corpus and is reported as one; an edit that does
# not apply is reported too, since a mutant that never applied is a green run
# that means nothing at all -- the failure mode this file exists to catch,
# arriving through the back door. The edits live in mutate.py, one registered
# mutation per name below, each a literal that must match exactly once, so
# mutation-anchor-preflight.py proves them before any build as well.
#
# Each mutant executes inside an isolated temporary copy of the tea packages so
# the working tree is never edited in place and independent mutants can run in
# parallel through a bounded worker pool (default min(sched_affinity, 4),
# overridable via DAWN_TEA_CONTRACT_JOBS).
set -uo pipefail

# JVM CLI regression oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
cd "$root" || exit 1

dawnc="${DAWNC_BIN:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: mutants.sh [--dawnc <native dawnc>]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    *)
      echo "usage: mutants.sh [--dawnc <native dawnc>]" >&2
      exit 2
      ;;
  esac
done

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")" || exit $?
  unset DAWN_SEED_CHAIN DAWN_SEED
fi

if [ -n "${DAWN_TEA_CONTRACT_JOBS:-}" ]; then
  case "$DAWN_TEA_CONTRACT_JOBS" in
    *[!0-9]*|0)
      echo "FAIL: DAWN_TEA_CONTRACT_JOBS must be a positive integer, got '$DAWN_TEA_CONTRACT_JOBS'" >&2
      exit 1
      ;;
  esac
fi

# Keep explicit references to every mutated source file and test target visible
# for static gate dependency tracing.
targets=(
  packages/tea-core/src/diff.dawn
  packages/tea-core/src/walk.dawn
  packages/tea-term/src/widget.dawn
  packages/tea-dom/src/node.dawn
)
for t in "${targets[@]}"; do
  [ -f "$t" ] || { echo "FAIL: missing target $t" >&2; exit 1; }
done

# The mutants, by their names in mutate.py, in run order.
mutants=(
  # The reconciler: order, the three answers of `relate`, the tail ops, the
  # equality shortcut, and the descent.
  patch-order-swapped
  unrelated-becomes-inplace
  common-prefix-off-by-one
  no-equality-shortcut
  setself-keeps-donor-kids
  setself-args-swapped
  append-drops-existing
  truncate-off-by-one
  descend-wrong-index
  descend-loses-siblings

  # The walk, which routing is written on.
  walk-visits-children-first
  walk-path-not-extended

  # The vocabulary's side of the contract. Core is only ever as right as the
  # three functions it delegates to, so they get mutants of their own.
  kids-drops-the-styled-child
  rekid-styled-loses-its-style
  rekid-styled-not-total
  relate-ignores-the-style
  relate-restyles-instead-of-recursing
  relate-diffs-rows-against-columns
  relate-descends-into-a-leaf

  # Keyed pairing. Every one of these is a wrong answer that still type
  # checks and still terminates, and most of them still round-trip on some
  # inputs -- which is why the corpus has hand-picked shapes as well as a
  # generated sweep.
  keyed-never-pairs
  keyed-allows-duplicates
  keyed-drops-ascending
  keyed-place-skips-moves
  keyed-move-ends-swapped
  keyed-descends-at-the-old-index
  keyed-phases-swapped
  keyed-insert-ignores-its-position
  keyed-move-is-not-total

  # The vocabulary's half of keying: the key is part of a pair's fate, or a
  # list that fell back to indices pairs two different elements as one.
  relate-ignores-the-key
  key-is-not-carried-through-rekid
  wire-projection-drops-key
  wire-projection-erases-event
)

# The list and the registry are one set in one order, so a mutant cannot be
# registered and never run, nor listed and never registered.
registered="$(python3 -c 'import runpy, sys; print("\n".join(runpy.run_path(sys.argv[1])["MUTATIONS"]))' \
  scripts/tea-reconciler-contract/mutate.py)"
if [ "$registered" != "$(printf '%s\n' "${mutants[@]}")" ]; then
  echo "FAIL: mutants.sh's list and mutate.py's registry disagree" >&2
  exit 1
fi

dawn_java=""
jar=""
if [ -z "$dawnc" ]; then
  ./bin/dawn --version > /dev/null || exit 1
  dawn_java="$(DAWN_LAUNCHER_PRINT_JAVA=1 ./bin/dawn)" || exit 1
  jar="$root/build/dawn-selfhost.jar"
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/tea-mutants.XXXXXX")"
trap 'rm -rf "$work"' EXIT

mutate_py="$root/scripts/tea-reconciler-contract/mutate.py"
oracle_dir="$root/scripts/tea-reconciler-contract/oracle"
tea_core_dir="$root/packages/tea-core"
tea_term_dir="$root/packages/tea-term"
tea_dom_dir="$root/packages/tea-dom"
json_dir="$root/packages/json"

python3 -B - \
  "$dawnc" "$dawn_java" "$jar" "$work" "$mutate_py" "$oracle_dir" \
  "$tea_core_dir" "$tea_term_dir" "$tea_dom_dir" "$json_dir" \
  "${mutants[@]}" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
import sys

(
    dawnc,
    dawn_java,
    jar,
    work_str,
    mutate_py,
    oracle_dir,
    tea_core_dir,
    tea_term_dir,
    tea_dom_dir,
    json_dir,
) = sys.argv[1:11]
mutants = sys.argv[11:]
work = Path(work_str)

PROBE_CMD = (
    [dawnc, "test", "-O0"]
    if dawnc
    else [
        dawn_java,
        "-XX:-UsePerfData",
        "-XX:+UseSerialGC",
        "-XX:TieredStopAtLevel=1",
        "-jar",
        jar,
        "test",
    ]
)


def resolve_jobs() -> int:
    raw = os.environ.get("DAWN_TEA_CONTRACT_JOBS", "")
    if raw:
        if not raw.isdigit() or int(raw) < 1:
            print(f"FAIL: DAWN_TEA_CONTRACT_JOBS must be a positive integer, got '{raw}'", file=sys.stderr)
            raise SystemExit(1)
        return int(raw)
    try:
        avail = len(os.sched_getaffinity(0))
    except AttributeError:
        avail = os.cpu_count() or 1
    return max(1, min(avail, 4))


def run_one(name: str) -> tuple[str, str]:
    mdir = work / f"m-{name}"
    pkgs = mdir / "packages"
    pkgs.mkdir(parents=True, exist_ok=True)
    shutil.copytree(tea_core_dir, pkgs / "tea-core")
    shutil.copytree(tea_term_dir, pkgs / "tea-term")
    shutil.copytree(tea_dom_dir, pkgs / "tea-dom")
    (pkgs / "json").symlink_to(json_dir, target_is_directory=True)
    oracle_parent = mdir / "scripts/tea-reconciler-contract"
    oracle_parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(oracle_dir, oracle_parent / "oracle")

    try:
        mut = subprocess.run(
            ["python3", "-B", mutate_py, name, str(mdir)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        if mut.returncode != 0:
            reason = mut.stdout.strip()
            return "hole", f"NOT APPLIED: {name} ({reason}; the mutant is vacuous)"

        # Ordered so that a mutant the terminal already sees still costs one run.
        for target in (
            pkgs / "tea-term",
            oracle_parent / "oracle",
            pkgs / "tea-dom",
        ):
            r = subprocess.run(
                [*PROBE_CMD, str(target)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            if r.returncode != 0:
                return "killed", f"killed: {name}"
        return "hole", f"HOLE: {name} survived, the suites do not see it"
    finally:
        shutil.rmtree(mdir, ignore_errors=True)


def main() -> None:
    jobs = resolve_jobs()
    holes = 0
    killed = 0
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        for status, line in pool.map(run_one, mutants):
            print(line, flush=True)
            if status == "killed":
                killed += 1
            else:
                holes += 1

    if holes != 0:
        print(f"FAIL: {holes} of {len(mutants)} mutant(s) unaccounted for", file=sys.stderr)
        raise SystemExit(1)
    print(f"PASS  {killed}/{len(mutants)} mutant(s) killed", flush=True)


if __name__ == "__main__":
    main()
PY
