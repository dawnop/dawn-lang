#!/usr/bin/env bash
# Contract test for the tagged immediates (docs/native-immediates-design.md).
#
#   ./scripts/imm-contract/run.sh
#
# An erased Int or Bool is a word with its low bit set that points at nothing.
# Every place in the runtime that reads a header or a box has to ask before it
# dereferences, and a place that forgets does not compute a wrong answer, it
# segfaults -- on a program that holds an immediate, and on no other. So the
# gate that the points are all covered cannot be a corpus run: the corpus is
# green exactly when nothing forgot, and "nothing forgot" and "nothing looked"
# are the same transcript. This script holds the other half. It builds the
# runtime once per point with that point's question removed (mutate.py) and
# requires the case that owns the point to go red -- by exit status, because
# the interesting reds are signals and sanitizer reports, not assertions.
#
# Five builds of the unmutated runtime have to be green first, and the same
# builds run each mutant:
#
#   plain        -O1
#   inline       -O2 -DDAWN_RT_INLINE_RC (dup and drop's hot paths in the header)
#   asan         AddressSanitizer with leak detection: a heap fallback box that
#                leaks, or an immediate that is freed, is a report
#   imm31        plain with DAWN_IMM_BITS=31, the immediate range of a wasm32
#                build on a 64-bit host: values between 2^30 and 2^62 take the
#                fallback path that the 63-bit range reaches only at the edges
#   inline-asan  the inline build under AddressSanitizer
#
# matrix.txt names the roster (`assert`) and, per mutant and build, the cases
# that must be red (`red`). A mutant with no red row is a mutant nobody ran.
set -euo pipefail

DAWNC="${DAWNC_BIN:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] || { echo "error: --dawnc requires a path" >&2; exit 2; }
      DAWNC="$2"; shift 2 ;;
    --dawnc=*)
      DAWNC="${1#--dawnc=}"; shift ;;
    *)
      echo "usage: $(basename "$0") [--dawnc <path>]" >&2
      exit 2 ;;
  esac
done

# JVM C emitter fallback when no native driver is supplied.
if [ -z "$DAWNC" ]; then export DAWN_SEED_CHAIN=jar; fi

if [ -n "${DAWN_IMM_CONTRACT_JOBS:-}" ]; then
  case "$DAWN_IMM_CONTRACT_JOBS" in
    *[!0-9]*|0)
      echo "FAIL: DAWN_IMM_CONTRACT_JOBS must be a positive integer, got '$DAWN_IMM_CONTRACT_JOBS'" >&2
      exit 1
      ;;
  esac
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$root/scripts/native_driver_contract.sh"
if [ -n "$DAWNC" ]; then
  DAWNC="$(dawn_resolve_native_driver "$root" "$DAWNC")"
fi
here="$root/scripts/imm-contract"
cc_bin="${CC:-cc}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# Keep explicit references to all inputs visible for static gate dependency tracing.
matrix_txt="$here/matrix.txt"
mutate_py="$here/mutate.py"
imm_test_c="$here/imm_test.c"
imm_dawn="$here/imm.dawn"
imm_expect="$here/imm.expect"
rt_dir="$root/runtime/c"
rt_c="$root/runtime/c/dawn_rt.c"
rt_h="$root/runtime/c/dawn_rt.h"

# Emit imm.c up front via the sanctioned native/JVM driver contract and prepare
# the emitter-mutant C file so the Python worker pool only builds and runs C.
dawn_emitc "$root" "$DAWNC" "$imm_dawn" -o "$work/imm.c"
grep -q 'dawn_peek_int(' "$work/imm.c" || fail "imm.dawn's C has no dawn_peek_int: the emitter stopped asking"
cat > "$work/direct.h" <<'DIRECT'
#define dawn_direct_int(x) (((dawn_box *)(x))->val.i)
#define dawn_direct_bool(x) (((dawn_box *)(x))->val.b)
DIRECT
sed -e 's/dawn_peek_int(/dawn_direct_int(/g' -e 's/dawn_peek_bool(/dawn_direct_bool(/g' "$work/imm.c" > "$work/imm-direct.c"
cmp -s "$work/imm.c" "$work/imm-direct.c" && fail "the emitter mutant changed nothing"

python3 -B - \
  "$cc_bin" "$work" "$matrix_txt" "$mutate_py" "$imm_test_c" \
  "$work/imm.c" "$work/imm-direct.c" "$work/direct.h" "$imm_expect" \
  "$rt_dir" "$rt_c" "$rt_h" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import difflib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

(
    cc_bin,
    work_str,
    matrix_txt,
    mutate_py,
    imm_test_c,
    imm_c_path,
    imm_direct_c_path,
    direct_h_path,
    imm_expect_path,
    rt_dir,
    rt_c,
    rt_h,
) = sys.argv[1:13]

work = Path(work_str)
WARN = ["-Wall", "-Wextra", "-Werror", "-Wno-unused-parameter", "-Wno-unused-function"]
COMMON = ["-std=c11", "-g", "-fwrapv", "-fexceptions", "-fno-strict-aliasing", "-ffp-contract=off", "-pthread", *WARN]
RUN_TIMEOUT = 60

VARIANT_FLAGS = {
    "plain": ["-O1"],
    "inline": ["-O2", "-DDAWN_RT_INLINE_RC"],
    "asan": ["-O1", "-fno-omit-frame-pointer", "-fsanitize=address"],
    "imm31": ["-O1", "-DDAWN_IMM_BITS=31"],
    "inline-asan": ["-O1", "-DDAWN_RT_INLINE_RC", "-fno-omit-frame-pointer", "-fsanitize=address"],
}


def fail(msg: str) -> None:
    print(f"FAIL: {msg}", file=sys.stderr, flush=True)
    raise SystemExit(1)


def resolve_jobs() -> int:
    raw = os.environ.get("DAWN_IMM_CONTRACT_JOBS", "")
    if raw:
        if not raw.isdigit() or int(raw) < 1:
            fail(f"DAWN_IMM_CONTRACT_JOBS must be a positive integer, got '{raw}'")
        return int(raw)
    try:
        avail = len(os.sched_getaffinity(0))
    except AttributeError:
        avail = os.cpu_count() or 1
    return max(1, min(avail, 4))


def parse_matrix() -> tuple[list[str], list[str], dict[str, list[tuple[str, list[str]]]]]:
    roster: list[str] = []
    mutants_order: list[str] = []
    # mutation -> {build_name: [cases...]}
    red_map: dict[str, dict[str, list[str]]] = {}
    for line in Path(matrix_txt).read_text(encoding="utf-8").splitlines():
        parts = line.split("\t")
        if not parts:
            continue
        if parts[0] == "assert":
            roster.append(parts[1])
        elif parts[0] == "red":
            m, b, c = parts[1], parts[2], parts[3]
            if m not in red_map:
                mutants_order.append(m)
                red_map[m] = {}
            red_map[m].setdefault(b, []).append(c)
    structured: dict[str, list[tuple[str, list[str]]]] = {}
    for m in mutants_order:
        # Match original `sort -u` order of build_names per mutant.
        structured[m] = [(b, red_map[m][b]) for b in sorted(red_map[m])]
    return roster, mutants_order, structured


def build_imm_test(variant: str, inc_dir: Path, out: Path, mutant_build: bool = False) -> subprocess.CompletedProcess:
    flags = list(VARIANT_FLAGS[variant])
    if mutant_build:
        flags.append("-w")
    return subprocess.run(
        [cc_bin, *COMMON, *flags, "-I", str(inc_dir), "-o", str(out), imm_test_c, "-lm"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
    )


def run_case_passes(binary: Path, case_name: str) -> bool:
    env = {**os.environ, "ASAN_OPTIONS": "detect_leaks=1"}
    try:
        r = subprocess.run(
            [str(binary), "--case", case_name],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env=env,
            timeout=RUN_TIMEOUT,
        )
        return r.returncode == 0
    except subprocess.TimeoutExpired:
        return False


def main() -> None:
    jobs = resolve_jobs()
    roster, mutants_order, red_map = parse_matrix()
    roster_text = "\n".join(roster) + ("\n" if roster else "")
    if not mutants_order:
        fail("matrix.txt names no mutant")

    print("== roster ==", flush=True)
    print("== baseline ==", flush=True)

    def run_baseline_variant(variant: str) -> list[str]:
        exe = work / f"base-{variant}"
        bld = build_imm_test(variant, Path(rt_dir), exe, mutant_build=False)
        if bld.returncode != 0:
            sys.stderr.write(bld.stdout)
            fail(f"baseline {variant} did not compile")
        lst = subprocess.run([str(exe), "--list"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if lst.returncode != 0 or lst.stdout != roster_text:
            diff = "".join(
                difflib.unified_diff(
                    roster_text.splitlines(keepends=True),
                    lst.stdout.splitlines(keepends=True),
                    fromfile="roster.txt",
                    tofile=f"{variant} --list",
                )
            )
            sys.stdout.write(diff)
            fail("matrix.txt names a different roster than imm_test.c runs")
        env = {**os.environ, "ASAN_OPTIONS": "detect_leaks=1"}
        try:
            run_r = subprocess.run(
                [str(exe)],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                errors="replace",
                env=env,
                timeout=RUN_TIMEOUT * 4,
            )
        except subprocess.TimeoutExpired:
            fail(f"the unmutated runtime timed out in the {variant} build")
        lines = [f"  {variant}: {ln}" for ln in run_r.stdout.splitlines()]
        if run_r.returncode != 0 or any(ln.endswith(" FAIL") for ln in run_r.stdout.splitlines()):
            for ln in lines:
                print(ln, flush=True)
            fail(f"the unmutated runtime does not satisfy the contract in the {variant} build")
        return lines

    base_variants = ["plain", "inline", "asan", "imm31", "inline-asan"]
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        for lines in pool.map(run_baseline_variant, base_variants):
            for ln in lines:
                print(ln, flush=True)

    print("== mutants ==", flush=True)

    rt_c_bytes = Path(rt_c).read_bytes()
    rt_h_bytes = Path(rt_h).read_bytes()

    def run_mutant(mutation: str) -> list[str]:
        mdir = work / f"m-{mutation}"
        mdir.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(rt_c, mdir / "dawn_rt.c")
        shutil.copyfile(rt_h, mdir / "dawn_rt.h")
        mut = subprocess.run(
            ["python3", "-B", mutate_py, mutation, str(mdir)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        if mut.returncode != 0:
            sys.stderr.write(mut.stdout)
            fail(f"{mutation} mutation failed to apply")
        if (mdir / "dawn_rt.h").read_bytes() == rt_h_bytes and (mdir / "dawn_rt.c").read_bytes() == rt_c_bytes:
            fail(f"{mutation} changed nothing")

        out_lines: list[str] = []
        for build_name, cases in red_map[mutation]:
            san_twin = "inline-asan" if build_name == "inline" else "asan"
            for variant in (build_name, san_twin):
                exe = mdir / f"bin-{variant}"
                bld = build_imm_test(variant, mdir, exe, mutant_build=True)
                if bld.returncode != 0:
                    sys.stderr.write(bld.stdout)
                    fail(f"{mutation} did not compile in the {variant} build")
                for c in cases:
                    if run_case_passes(exe, c):
                        fail(f"{mutation}: case {c} stayed green in the {variant} build")
                    out_lines.append(f"red   {mutation:<34s} {variant:<12s} {c}")
        shutil.rmtree(mdir, ignore_errors=True)
        return out_lines

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        for lines in pool.map(run_mutant, mutants_order):
            for ln in lines:
                print(ln, flush=True)

    print("== emitted C ==", flush=True)
    imm_expect_text = Path(imm_expect_path).read_text(encoding="utf-8")
    direct_h = Path(direct_h_path)
    imm_direct_c = Path(imm_direct_c_path)

    def build_and_run_c(variant: str, src: Path, out_bin: Path, extra_flags: list[str]) -> tuple[int, str, str]:
        flags = list(VARIANT_FLAGS[variant])
        bld = subprocess.run(
            [cc_bin, "-std=c11", "-g", "-fwrapv", "-fexceptions", "-fno-strict-aliasing",
             "-ffp-contract=off", "-pthread", "-w", *flags, *extra_flags,
             "-I", rt_dir, "-o", str(out_bin), str(src), rt_c, "-lm"],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        if bld.returncode != 0:
            sys.stderr.write(bld.stdout)
            fail(f"failed to compile {src.name} in the {variant} build")
        env = {**os.environ, "ASAN_OPTIONS": "detect_leaks=1"}
        try:
            r = subprocess.run(
                [str(out_bin)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                errors="replace",
                env=env,
                timeout=RUN_TIMEOUT,
            )
            return r.returncode, r.stdout, r.stderr
        except subprocess.TimeoutExpired:
            return 124, "", "timeout\n"

    def run_emitted_pos(variant: str) -> str:
        rc, out, err = build_and_run_c(variant, Path(imm_c_path), work / f"imm-{variant}", [])
        if rc != 0:
            sys.stderr.write(err)
            fail(f"imm.dawn failed in the {variant} build")
        if out != imm_expect_text:
            diff = "".join(
                difflib.unified_diff(
                    imm_expect_text.splitlines(keepends=True),
                    out.splitlines(keepends=True),
                    fromfile=imm_expect_path,
                    tofile=f"imm-{variant}.out",
                )
            )
            sys.stdout.write(diff)
            fail(f"imm.dawn's native transcript differs from the JVM one ({variant})")
        return f"  {variant}: 28 lines, equal to the JVM transcript"

    def run_emitted_neg(variant: str) -> str:
        rc, out, _ = build_and_run_c(
            variant, imm_direct_c, work / f"imm-direct-{variant}", ["-include", str(direct_h)]
        )
        if rc == 0 and out == imm_expect_text:
            fail(f"emit-reads-the-box stayed green in the {variant} build")
        return f"red   {'emit-reads-the-box':<34s} {variant:<12s} imm.dawn"

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        pos_futs = [pool.submit(run_emitted_pos, v) for v in ("plain", "inline", "asan", "imm31")]
        neg_futs = [pool.submit(run_emitted_neg, v) for v in ("plain", "asan")]
        for fut in pos_futs:
            print(fut.result(), flush=True)
        for fut in neg_futs:
            print(fut.result(), flush=True)

    print(f"imm contract ok ({len(mutants_order)} runtime mutants, 1 emitter mutant)", flush=True)


if __name__ == "__main__":
    main()
PY
