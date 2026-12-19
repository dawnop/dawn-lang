#!/usr/bin/env bash
# Checker diagnostic golden corpus. See README.md in this directory for what it
# does and does not claim.
#
#   ./scripts/checker-corpus/run.sh                  # compare against the goldens
#   ./scripts/checker-corpus/run.sh --record         # regenerate them
#   ./scripts/checker-corpus/run.sh --dawnc <path>   # pure-native zero-Java run
#   ./scripts/checker-corpus/run.sh --only-java      # JVM-only `use java` subset
#
# Each cases/<name>.dawn (or cases/<name>.d/entry.dawn, for the few that need a
# second module) is checked with `dawn __check`, whose `D` lines carry span,
# text and hint for every diagnostic in emission order. (`dawn check` is the
# human-facing command and stopped printing the dump when it learned to exit
# non-zero; the dump lives only under the hidden name now.)
# cases/<name>.expected holds
# those lines verbatim, minus the directory part of the path. Order is the
# point: `cerr` appends, so the golden fails on a reordering that no assertion
# about individual messages would see.
set -euo pipefail

# JVM CLI regression oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar
# Short-lived batched __parse/__check JVMs finish faster under C1-only without
# C2 JIT thread contention across concurrent workers; output is byte-identical.
export DAWN_JVM_OPTS="${DAWN_JVM_OPTS:--Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1}"
cd "$(dirname "$0")/../.."
# shellcheck source=scripts/native_driver_contract.sh
source "$PWD/scripts/native_driver_contract.sh"
here=scripts/checker-corpus

dawnc="${DAWNC_BIN:-}"
only_java=0
rest_args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: run.sh [--dawnc <native dawnc>] [--only-java]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: run.sh [--dawnc <native dawnc>] [--only-java]" >&2; exit 2; }
      shift
      ;;
    --only-java)
      only_java=1
      shift
      ;;
    *)
      rest_args+=("$1")
      shift
      ;;
  esac
done
set -- "${rest_args[@]+"${rest_args[@]}"}"

if [ "$only_java" -eq 1 ]; then
  if [ -n "$dawnc" ]; then
    echo "error: --only-java cannot be combined with --dawnc / DAWNC_BIN" >&2
    exit 2
  fi
  if [ "$#" -gt 0 ]; then
    echo "error: --only-java cannot be combined with $1" >&2
    exit 2
  fi
fi

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$PWD" "$dawnc")"
  if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != "--execute-selector" ]; }; then
    echo "error: --dawnc / DAWNC_BIN cannot be combined with $1" >&2
    exit 2
  fi
  unset DAWN_SEED_CHAIN DAWN_SEED
fi

mode=check
selector=
case "${1:-}" in
  --execute-selector)
    selector=${CHECKER_CORPUS_SELECTOR:?missing checker selector}
    case "$selector" in 0|1) ;; *) echo 'FAIL: checker selector out of range' >&2; exit 1 ;; esac
    [ -f "${CHECKER_CORPUS_CASES:?missing checker cases}" ]
    [ -n "${CHECKER_CORPUS_COMPLETED:?missing checker completion log}" ]
    ;;
  --record) mode=record ;;
  '') ;;
  *) exec python3 -I -B "$here/shards.py" "$@" ;;
esac

# Every Cx field says why it is not frame state (#204). The isolated_* cases
# below hold the fields that are; this holds the rest to having an answer.
# No build needed, so it runs first.
if [ "$selector" != 1 ] && [ "$only_java" -eq 0 ]; then
  ./scripts/checker-corpus/frame-triage.py --selftest
  ./scripts/checker-corpus/frame-triage.py
fi

# Warm the toolchain jar once serially so concurrent batches read a current jar.
if [ -z "$dawnc" ]; then
  ./bin/dawn --version > /dev/null
fi

TMP=${TMPDIR:-/tmp}/checker-corpus.$$
mkdir -p "$TMP"
trap 'rm -rf "$TMP"' EXIT

targets=()
for f in "$here"/cases/*.dawn; do
  [ -e "$f" ] || continue
  targets+=("$f")
done
for d in "$here"/cases/*.d; do
  [ -d "$d" ] || continue
  if [ ! -f "$d/entry.dawn" ]; then
    echo "FAIL: $d is a multi-module case with no entry.dawn" >&2
    exit 1
  fi
  targets+=("$d/entry.dawn")
done
if [ -n "$selector" ]; then
  targets=()
  while IFS= read -r f; do targets+=("$f"); done < "$CHECKER_CORPUS_CASES"
  [ "${#targets[@]}" -gt 0 ] || { echo 'FAIL: empty checker selector' >&2; exit 1; }
fi

printf '%s\n' "${targets[@]}" > "$TMP/targets"
CHECKER_CORPUS_MODE="$mode" \
CHECKER_CORPUS_CASES_DIR="$here/cases" \
CHECKER_CORPUS_SELECTOR="$selector" \
CHECKER_CORPUS_STATS="$TMP/stats" \
CHECKER_CORPUS_DAWNC="$dawnc" \
CHECKER_CORPUS_ONLY_JAVA="$only_java" \
python3 -I -B - "$TMP/targets" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import difflib
import os
from pathlib import Path
import re
import subprocess
import sys

NORM_RE = re.compile(r"\t[^\t]*/([^\t/]*)\t")
USE_JAVA_RE = re.compile(r"^\s*use\s+java\b", re.M)
NATIVE_NO_JAVA_ERR = "`use java` is not available in this compiler"
DAWNC = os.environ.get("CHECKER_CORPUS_DAWNC", "").strip()
COMPILER = DAWNC if DAWNC else "./bin/dawn"


def is_use_java_case(path_str: str) -> bool:
    p = Path(path_str)
    files = sorted(p.parent.glob("*.dawn")) if p.parent.suffix == ".d" else [p]
    for src in files:
        if USE_JAVA_RE.search(src.read_text(encoding="utf-8")):
            return True
    return False


def detect_jobs(n_targets: int) -> int:
    raw = os.environ.get("DAWN_CHECKER_CORPUS_JOBS", "").strip()
    if raw:
        jobs = int(raw)
    else:
        try:
            cpus = len(os.sched_getaffinity(0))
        except AttributeError:
            cpus = os.cpu_count() or 4
        jobs = min(cpus, 4)
    return max(1, min(jobs, n_targets))


def split_sections(output: str, expected: list[str]) -> dict[str, list[str]]:
    wanted = set(expected)
    sections: dict[str, list[str]] = {}
    cur: str | None = None
    buf: list[str] = []
    for line in output.splitlines():
        if line.startswith("== ") and line.endswith(" =="):
            cand = line[3:-3]
            if cand in wanted:
                if cur is not None:
                    sections[cur] = buf
                cur = cand
                buf = []
                continue
        if cur is not None:
            buf.append(line)
    if cur is not None:
        sections[cur] = buf
    return sections


def run_batch(mode: str, files: list[str], merge_stderr: bool) -> dict[str, list[str]]:
    if not files:
        return {}
    stderr_opt = subprocess.STDOUT if merge_stderr else subprocess.PIPE
    proc = subprocess.run(
        [COMPILER, mode, *files],
        stdout=subprocess.PIPE,
        stderr=stderr_opt,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    sections = split_sections(proc.stdout, files)
    if proc.returncode == 0 and all(f in sections for f in files):
        return sections
    if len(files) == 1:
        err = (proc.stderr or "") if not merge_stderr else proc.stdout
        raise RuntimeError(
            f"{COMPILER} {mode} {files[0]} failed (exit {proc.returncode}): {err.strip()}"
        )
    mid = len(files) // 2
    out = run_batch(mode, files[:mid], merge_stderr)
    out.update(run_batch(mode, files[mid:], merge_stderr))
    return out


def case_name(path_str: str) -> str:
    p = Path(path_str)
    if p.name == "entry.dawn" and p.parent.suffix == ".d":
        return p.parent.stem
    return p.stem


def process_chunk(files: list[str]) -> dict[str, tuple[list[str], list[str]]]:
    parsed = run_batch("__parse", files, merge_stderr=True)
    parse_errs: dict[str, list[str]] = {}
    ok_files: list[str] = []
    for f in files:
        errs = [ln for ln in parsed[f] if ln.startswith("!")]
        if errs:
            parse_errs[f] = errs
        else:
            ok_files.append(f)
    checked = run_batch("__check", ok_files, merge_stderr=False) if ok_files else {}
    res: dict[str, tuple[list[str], list[str]]] = {}
    for f in files:
        if f in parse_errs:
            res[f] = (parse_errs[f], [])
        else:
            d_lines = [
                NORM_RE.sub(r"\t\1\t", ln, count=1)
                for ln in checked[f]
                if ln.startswith("D")
            ]
            res[f] = ([], d_lines)
    return res


def main() -> None:
    targets = [
        ln for ln in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines() if ln
    ]
    mode = os.environ["CHECKER_CORPUS_MODE"]
    cases_dir = Path(os.environ["CHECKER_CORPUS_CASES_DIR"])
    selector = os.environ.get("CHECKER_CORPUS_SELECTOR", "")
    completed_path = os.environ.get("CHECKER_CORPUS_COMPLETED", "")
    stats_path = Path(os.environ["CHECKER_CORPUS_STATS"])
    only_java = os.environ.get("CHECKER_CORPUS_ONLY_JAVA", "0") == "1"

    if only_java:
        targets = [f for f in targets if is_use_java_case(f)]
        if not targets:
            stats_path.write_text("1 0 0 0\n", encoding="utf-8")
            return

    jobs = detect_jobs(len(targets))
    chunks = [targets[i::jobs] for i in range(jobs)]
    results: dict[str, tuple[list[str], list[str]]] = {}
    if jobs == 1:
        results.update(process_chunk(chunks[0]))
    else:
        with ThreadPoolExecutor(max_workers=jobs) as pool:
            for part in pool.map(process_chunk, chunks):
                results.update(part)

    fail = 0
    n = 0
    n_diags = 0
    n_jvm_only = 0
    completed: list[str] = []

    for f in targets:
        name = case_name(f)
        want = cases_dir / f"{name}.expected"
        parse_errs, d_lines = results[f]

        # A case that does not parse never reaches the checker (analyze.dawn skips
        # check_module when the module has parse diagnostics), so its golden would
        # silently be a *parser* golden. This corpus is about the checker; a case
        # that stops parsing is a broken case, not a new expectation.
        if parse_errs:
            print(
                f"FAIL: {name} does not parse -- this corpus only records checker diagnostics",
                file=sys.stderr,
            )
            for ln in parse_errs[:3]:
                print(ln, file=sys.stderr)
            fail = 1
            continue

        if DAWNC and is_use_java_case(f):
            if not any(NATIVE_NO_JAVA_ERR in ln for ln in d_lines):
                print(
                    f"FAIL: {name} uses `use java` but --dawnc did not report native Java refusal",
                    file=sys.stderr,
                )
                fail = 1
            else:
                n_jvm_only += 1
                if selector:
                    completed.append(name)
                print(f"SKIP checker case {name} (jvm-only use-java; native parse and refusal verified)")
            continue

        # `D <path> <lo> <hi> <msg> <hint>`; drop the directory so the golden does not
        # depend on where the repository sits.
        got = ("\n".join(d_lines) + "\n") if d_lines else ""

        if mode == "record":
            want.write_text(got, encoding="utf-8")
            n_diags += len(d_lines)
            n += 1
            continue

        if not want.is_file():
            print(f"FAIL: {name} has no golden at {want}; run --record", file=sys.stderr)
            fail = 1
            continue

        want_text = want.read_text(encoding="utf-8")
        if want_text != got:
            print(f"FAIL: {name} diagnostics changed (- golden, + now):", file=sys.stderr)
            diff_lines = list(
                difflib.unified_diff(
                    want_text.splitlines(True),
                    got.splitlines(True),
                    fromfile=str(want),
                    tofile=f"{name}.got",
                )
            )
            for ln in diff_lines[2:40]:
                sys.stderr.write(ln)
            fail = 1
        else:
            n += 1
            n_diags += len(want_text.splitlines())
            if selector:
                completed.append(name)
            print(f"PASS checker case {name}")

    if selector and completed:
        with open(completed_path, "a", encoding="utf-8") as stream:
            stream.write("\n".join(completed) + "\n")

    stats_path.write_text(f"{fail} {n} {n_diags} {n_jvm_only}\n", encoding="utf-8")


if __name__ == "__main__":
    main()
PY
read -r fail n n_diags n_jvm_only < "$TMP/stats"

# Coverage against the `cerr` call sites themselves: a message that no case
# reaches is invisible to every golden above, so the set of unreached sites is
# a ratchet in both directions -- adding one fails the build, and so does
# covering one without striking it off uncovered.txt.
if [ -z "$selector" ] && [ "$only_java" -eq 0 ]; then ./scripts/checker-corpus/coverage.py --selftest; fi
if [ "$mode" = record ]; then
  echo "recorded $n cases, $n_diags diagnostics"
  ./scripts/checker-corpus/coverage.py --record
  exit 0
fi

[ "$fail" = 0 ] || { echo "FAIL: checker corpus" >&2; exit 1; }

if [ "$only_java" -eq 1 ]; then
  if [ "$n" -le 0 ]; then
    echo "FAIL: --only-java matched 0 use-java cases" >&2
    exit 1
  fi
  echo "OK: checker corpus (--only-java) -- $n use-java cases, $n_diags diagnostics in the recorded order"
  exit 0
fi

if [ -n "$dawnc" ]; then
  if [ -z "$selector" ]; then
    ./scripts/checker-corpus/coverage.py
    echo "OK: checker corpus (--dawnc) -- $n pure-Dawn cases, $n_diags diagnostics in the recorded order ($n_jvm_only jvm-only use-java cases parse/refusal-verified; bitwise JVM mutant closeout skipped under --dawnc)"
  else
    echo "OK: checker selector $selector (--dawnc) -- $n pure-Dawn cases, $n_diags diagnostics in the recorded order ($n_jvm_only jvm-only use-java cases parse/refusal-verified; global coverage awaits the complete union)"
  fi
  exit 0
fi

if [ -z "$selector" ]; then
  ./scripts/checker-corpus/coverage.py
  echo "OK: checker corpus -- $n cases, $n_diags diagnostics in the recorded order"
else
  echo "OK: checker selector $selector -- $n cases, $n_diags diagnostics in the recorded order; global coverage awaits the complete union"
fi

# Diagnostic bytes alone cannot prove the Int route or finite-width semantics.
if [ "$selector" != 1 ]; then
  if [ -n "$selector" ]; then
    python3 scripts/bitwise-contract/check.py | tee "${CHECKER_CORPUS_BITWISE_LOG:?missing bitwise transcript}"
  else
    python3 scripts/bitwise-contract/check.py
  fi
  if [ -n "$selector" ]; then printf '%s\n' '@bitwise' >> "$CHECKER_CORPUS_COMPLETED"; fi
fi
