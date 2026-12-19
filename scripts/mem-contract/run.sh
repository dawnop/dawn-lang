#!/usr/bin/env bash
# Contract test for the `I64Buf` and `F64Buf` primitives and their byte endpoints (docs/mem-buffer-design.md 5, 6).
#
#   ./scripts/mem-contract/run.sh
#   ./scripts/mem-contract/run.sh --dawnc <native dawnc> [--skip-jvm]
#   ./scripts/mem-contract/run.sh --jvm-only
#
# There is no `--record`. `expected.txt` is the answer the design gives, written
# down before either backend was asked; recording it from a run would make it a
# report of what the compiler does rather than a check on it. Change what the
# probe prints and hand-edit the file to match.
#
# Unlike `Array`, a buffer is a type user code may name, so probe.dawn is an
# ordinary program over std/mem and needs no copy of std. It is held to
# expected.txt three ways:
#
#   * the JVM backend, where the buffer is a `long[]` and the access methods
#     are static methods of dawn/rt/Mem;
#   * the native backend, where it is a counted C object, compiled at -O2;
#   * the native backend again under AddressSanitizer, LeakSanitizer and
#     UndefinedBehaviorSanitizer, which is what notices a copy that runs one
#     element past a buffer or a buffer nothing frees.
#
# All three have to print the same bytes, panic wording included: a panic
# message is a value once `catch_panic` hands it back, so the backends may not
# disagree on it. The index lines include 2^32 + 5, which a check made after
# truncating to 32 bits would read as slot 5.
#
# A fourth check is not about output. The native `at`/`set`/`len` are
# `static inline` so that a loop over a buffer costs a compare and a load and
# not a call per access (1.7x a JVM bcrypt out of line, 1.0x inlined; design
# 6.1), and a call that went back out of line would still print the right
# lines. So the probe's assembly must not mention them at all: an inlined
# function leaves no symbol behind.
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/mem-contract"

dawnc="${DAWNC_BIN:-}"
skip_jvm=0
jvm_only=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: run.sh [--dawnc <native dawnc>] [--skip-jvm | --jvm-only]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: run.sh [--dawnc <native dawnc>] [--skip-jvm | --jvm-only]" >&2; exit 2; }
      shift
      ;;
    --skip-jvm)
      skip_jvm=1
      shift
      ;;
    --jvm-only)
      jvm_only=1
      shift
      ;;
    *)
      echo "usage: run.sh [--dawnc <native dawnc>] [--skip-jvm | --jvm-only]" >&2
      exit 2
      ;;
  esac
done

if [ "$skip_jvm" -eq 1 ] && [ "$jvm_only" -eq 1 ]; then
  echo "error: --skip-jvm and --jvm-only are mutually exclusive" >&2
  exit 2
fi
if [ "$jvm_only" -eq 1 ] && [ -n "$dawnc" ]; then
  echo "error: --jvm-only cannot be combined with --dawnc / DAWNC_BIN" >&2
  exit 2
fi

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
  skip_jvm=1
fi

if [ -n "${DAWN_MEM_CONTRACT_JOBS:-}" ]; then
  case "$DAWN_MEM_CONTRACT_JOBS" in
    *[!0-9]*|0)
      echo "FAIL: DAWN_MEM_CONTRACT_JOBS must be a positive integer, got '$DAWN_MEM_CONTRACT_JOBS'" >&2
      exit 1
      ;;
  esac
fi

dawn_java=""
jar=""
if [ -z "$dawnc" ]; then
  "$root/bin/dawn" --version > /dev/null
  dawn_java="$(DAWN_LAUNCHER_PRINT_JAVA=1 "$root/bin/dawn")"
  jar="$root/build/dawn-selfhost.jar"
fi
cc_bin="${CC:-cc}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Keep explicit references to all inputs visible for static gate dependency tracing.
probe_src="$here/probe.dawn"
expected_txt="$here/expected.txt"
order_src="$here/order.dawn"
kernel_src="$here/kernel.dawn"
rt_c="$root/runtime/c/dawn_rt.c"
rt_inc="$root/runtime/c"

python3 -B - \
  "$dawn_java" "$jar" "$dawnc" "$cc_bin" "$work" \
  "$probe_src" "$expected_txt" "$order_src" "$kernel_src" "$rt_c" "$rt_inc" \
  "$skip_jvm" "$jvm_only" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import difflib
import os
from pathlib import Path
import re
import subprocess
import sys

(
    dawn_java,
    jar,
    dawnc,
    cc_bin,
    work_str,
    probe_src,
    expected_txt,
    order_src,
    kernel_src,
    rt_c,
    rt_inc,
    skip_jvm_str,
    jvm_only_str,
) = sys.argv[1:14]

skip_jvm = skip_jvm_str == "1"
jvm_only = jvm_only_str == "1"

work = Path(work_str)
expected_bytes = Path(expected_txt).read_text(encoding="utf-8")

PROBE_JVM = [
    dawn_java,
    "-XX:-UsePerfData",
    "-Xss512m",
    "-XX:+UseSerialGC",
    "-XX:TieredStopAtLevel=1",
    "-jar",
    jar,
]
EMITC_CMD = [dawnc, "emitc"] if dawnc else [*PROBE_JVM, "__emitc"]
LOWER_CMD = [dawnc, "__lower"] if dawnc else [*PROBE_JVM, "__lower"]
CFLAGS = [
    "-std=c11",
    "-fwrapv",
    "-fexceptions",
    "-fno-strict-aliasing",
    "-ffp-contract=off",
    "-pthread",
    "-Wall",
    "-Wextra",
    "-Werror",
    "-Wno-unused-variable",
    "-Wno-unused-but-set-variable",
    "-Wno-unused-parameter",
    "-Wno-unused-label",
    "-Wno-parentheses-equality",
    "-I",
    rt_inc,
]


def resolve_jobs() -> int:
    raw = os.environ.get("DAWN_MEM_CONTRACT_JOBS", "")
    if raw:
        if not raw.isdigit() or int(raw) < 1:
            print(f"FAIL: DAWN_MEM_CONTRACT_JOBS must be a positive integer, got '{raw}'", file=sys.stderr)
            raise SystemExit(1)
        return int(raw)
    try:
        avail = len(os.sched_getaffinity(0))
    except AttributeError:
        avail = os.cpu_count() or 1
    return max(1, min(avail, 4))


def fail(msg: str) -> None:
    print(f"FAIL: {msg}", file=sys.stderr)
    raise SystemExit(1)


def check_diff(got: str, label: str) -> None:
    if got != expected_bytes:
        diff = "".join(
            difflib.unified_diff(
                expected_bytes.splitlines(keepends=True),
                got.splitlines(keepends=True),
                fromfile=expected_txt,
                tofile=label,
            )
        )
        sys.stdout.write(diff)
        fail(label)


def borrow_check_errors(c_path: Path) -> list[str]:
    text = c_path.read_text(encoding="utf-8")
    want = [
        ("dawn_std_2mem__at", True),
        ("dawn_std_2mem__set", True),
        ("dawn_kernel__feistel", True),
        ("dawn_kernel__rounds", False),
        ("dawn_kernel__schedule", False),
        ("dawn_kernel__init", False),
    ]
    errs: list[str] = []
    for name, bare in want:
        m = re.search(r"^[^\n]*\b" + name + r"\(([^\n)]*)\) \{\n(.*?)^\}", text, re.S | re.M)
        if not m:
            errs.append(f"FAIL: no definition of {name} in the emitted C")
            continue
        last = m.group(1).split(",")[-1].split()[-1]
        body = m.group(2)
        if not re.fullmatch(r"v\d+", last):
            errs.append(f"FAIL: {name} takes its evidence as `{last}`: owned, not borrowed")
            continue
        if bare:
            hits = re.findall(r"dawn_dup|dawn_drop|DAWN_OWN_FRAME|dawn_own\[", body)
        else:
            hits = re.findall(
                r"dawn_(?:dup|drop|take)\([(\w*&\s]*\b" + last + r"\b|dawn_own\[\d+\] = [(\w*&\s]*\b" + last + r"\s*;",
                body,
            )
        if hits:
            errs.append(f"FAIL: {name} counts its evidence `{last}` ({len(hits)} operations)")
    return errs


def leg_jvm_probe() -> str:
    r = subprocess.run([*PROBE_JVM, "run", probe_src], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if r.returncode != 0:
        sys.stderr.write(r.stderr)
        fail("the JVM run of the I64Buf probe failed")
    check_diff(r.stdout, "the JVM run of the I64Buf probe disagrees with expected.txt")
    return "PASS  JVM values, panics and workloads"


def leg_emit_probe() -> Path:
    probe_c = work / "probe.c"
    r = subprocess.run([*EMITC_CMD, probe_src, "-o", str(probe_c)], capture_output=True, text=True)
    if r.returncode != 0:
        sys.stderr.write(r.stdout + r.stderr)
        fail("failed to emit C for probe.dawn")
    return probe_c


def leg_native_probe(probe_c: Path) -> str:
    exe = work / "probe_native"
    r = subprocess.run([cc_bin, *CFLAGS, "-O2", "-o", str(exe), str(probe_c), rt_c, "-lm"], capture_output=True, text=True)
    if r.returncode != 0:
        sys.stderr.write(r.stdout + r.stderr)
        fail("failed to compile native I64Buf probe")
    try:
        run_r = subprocess.run([str(exe)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=60)
    except subprocess.TimeoutExpired:
        fail("the native I64Buf probe failed or took over 60s")
    if run_r.returncode != 0:
        sys.stderr.write(run_r.stderr)
        fail("the native I64Buf probe failed or took over 60s")
    check_diff(run_r.stdout, "the native build of the I64Buf probe disagrees with expected.txt")
    return "PASS  native values, panics and workloads"


def leg_asan_probe(probe_c: Path) -> str:
    san_c = work / "san_probe.c"
    san_exe = work / "san_probe"
    san_c.write_text("int main(void) { return 0; }\n", encoding="utf-8")
    chk = subprocess.run([cc_bin, "-fsanitize=address,undefined", "-o", str(san_exe), str(san_c)], capture_output=True, text=True)
    if chk.returncode != 0 or subprocess.run([str(san_exe)], capture_output=True).returncode != 0:
        sys.stderr.write(chk.stdout + chk.stderr)
        fail(f"{cc_bin} cannot build and run with -fsanitize=address,undefined")

    exe = work / "probe_asan"
    bld = subprocess.run(
        [cc_bin, *CFLAGS, "-O1", "-g", "-fsanitize=address,undefined", "-fno-sanitize-recover=undefined",
         "-o", str(exe), str(probe_c), rt_c, "-lm"],
        capture_output=True,
        text=True,
    )
    if bld.returncode != 0:
        sys.stderr.write(bld.stdout + bld.stderr)
        fail("failed to compile sanitized native I64Buf probe")

    env = {**os.environ, "ASAN_OPTIONS": "detect_leaks=1"}
    try:
        run_r = subprocess.run([str(exe)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env, timeout=120)
    except subprocess.TimeoutExpired:
        fail("the sanitized native I64Buf probe timed out")
    if run_r.returncode != 0:
        sys.stderr.write(run_r.stderr)
        fail("the sanitized native I64Buf probe reported an error")
    check_diff(run_r.stdout, "the sanitized native I64Buf probe disagrees with expected.txt")
    return "PASS  native under ASan, LeakSanitizer and UBSan"


def leg_inline_asm(probe_c: Path) -> str:
    asm = work / "probe.s"
    r = subprocess.run([cc_bin, *CFLAGS, "-O2", "-S", "-o", str(asm), str(probe_c)], capture_output=True, text=True)
    if r.returncode != 0:
        sys.stderr.write(r.stdout + r.stderr)
        fail("failed to compile probe.c to assembly")
    pat = re.compile(r"dawn_(?:i64|f64)buf_(?:at|set|len)")
    matches = [ln for ln in asm.read_text(encoding="utf-8").splitlines() if pat.search(ln)]
    if matches:
        for ln in matches[:5]:
            print(ln, file=sys.stderr)
        print(
            f"FAIL: dawn_i64buf_at/set/len or the f64buf twin left a symbol behind in the probe's assembly ({len(matches)} lines).",
            file=sys.stderr,
        )
        print("      They are static inline in dawn_rt.h so a buffer loop pays no call per access;", file=sys.stderr)
        print("      out of line they cost 1.7x on bcrypt (docs/mem-buffer-design.md 6.1).", file=sys.stderr)
        raise SystemExit(1)
    return "PASS  at, set and len compile inline"


def leg_core_order() -> str:
    core_dir = work / "core"
    r = subprocess.run([*LOWER_CMD, "--dump", str(core_dir), order_src], capture_output=True, text=True)
    if r.returncode != 0:
        sys.stderr.write(r.stdout + r.stderr)
        fail("failed to lower order.dawn")
    text = (core_dir / "order.core").read_text(encoding="utf-8")
    body = text.split("fn order.order", 1)[1].split("\nfn ", 1)[0]
    calls = re.findall(r"call direct std/mem\.(\w+)", body)
    want = ["at", "set", "at", "at"]
    if calls != want:
        print(f"FAIL: Core for order.dawn calls {calls}, want {want}", file=sys.stderr)
        print("      a read or a write was merged, moved or dropped (docs/mem-buffer-design.md 9, K3)", file=sys.stderr)
        raise SystemExit(1)
    if dawnc or skip_jvm:
        order_c = work / "order.c"
        order_exe = work / "order_native"
        em = subprocess.run([*EMITC_CMD, order_src, "-o", str(order_c)], capture_output=True, text=True)
        if em.returncode != 0:
            sys.stderr.write(em.stdout + em.stderr)
            fail("failed to emit C for order.dawn")
        bld = subprocess.run([cc_bin, *CFLAGS, "-O2", "-o", str(order_exe), str(order_c), rt_c, "-lm"], capture_output=True, text=True)
        if bld.returncode != 0:
            sys.stderr.write(bld.stdout + bld.stderr)
            fail("failed to compile order.c")
        run_r = subprocess.run([str(order_exe)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    else:
        run_r = subprocess.run([*PROBE_JVM, "run", order_src], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    got = run_r.stdout.rstrip("\n")
    if run_r.returncode != 0 or got != "7":
        fail(f"order.dawn printed '{got}', want 7 (first read 0, second read 7)")
    return "PASS  Core keeps reads and writes in order"


def leg_kernel_borrow() -> str:
    kernel_c = work / "kernel.c"
    r = subprocess.run([*EMITC_CMD, kernel_src, "-o", str(kernel_c)], capture_output=True, text=True)
    if r.returncode != 0:
        sys.stderr.write(r.stdout + r.stderr)
        fail("failed to emit C for kernel.dawn")
    errs = borrow_check_errors(kernel_c)
    if errs:
        for e in errs:
            print(e, file=sys.stderr)
        raise SystemExit(1)
    exe = work / "kernel_native"
    bld = subprocess.run([cc_bin, *CFLAGS, "-O2", "-o", str(exe), str(kernel_c), rt_c, "-lm"], capture_output=True, text=True)
    if bld.returncode != 0:
        sys.stderr.write(bld.stdout + bld.stderr)
        fail("failed to compile kernel.c")
    nat_r = subprocess.run([str(exe)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    got_k = nat_r.stdout.rstrip("\n")
    if dawnc or skip_jvm:
        if nat_r.returncode != 0 or not re.fullmatch(r"-?\d+", got_k):
            fail(f"the native kernel failed or printed non-integer '{got_k}'")
    else:
        jvm_r = subprocess.run([*PROBE_JVM, "run", kernel_src], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        want_k = jvm_r.stdout.rstrip("\n")
        if jvm_r.returncode != 0 or nat_r.returncode != 0 or got_k != want_k:
            fail(f"the native kernel printed '{got_k}', the JVM '{want_k}'")
    return "PASS  Mem evidence is borrowed in the generated C"


def leg_jvm_order() -> str:
    run_r = subprocess.run([*PROBE_JVM, "run", order_src], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    got = run_r.stdout.rstrip("\n")
    if run_r.returncode != 0 or got != "7":
        fail(f"JVM order.dawn printed '{got}', want 7 (first read 0, second read 7)")
    return "PASS  JVM keeps reads and writes in order"


def leg_jvm_kernel() -> str:
    jvm_r = subprocess.run([*PROBE_JVM, "run", kernel_src], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    want_k = jvm_r.stdout.rstrip("\n")
    if jvm_r.returncode != 0 or not re.fullmatch(r"-?\d+", want_k):
        sys.stderr.write(jvm_r.stderr)
        fail(f"the JVM kernel failed or printed non-integer '{want_k}'")
    return "PASS  JVM Mem kernel executes cleanly"


def leg_kernel_neg() -> str:
    owned_c = work / "kernel_owned.c"
    env = {**os.environ, "DAWN_RC_MODE_FLIPS": "kernel:feistel:4:3=both"}
    r = subprocess.run([*EMITC_CMD, kernel_src, "-o", str(owned_c)], capture_output=True, text=True, env=env)
    if r.returncode != 0:
        sys.stderr.write(r.stdout + r.stderr)
        fail("failed to emit owned-evidence negative control for kernel.dawn")
    errs = borrow_check_errors(owned_c)
    if not errs:
        fail("the evidence-borrow check passed on C that passes the evidence owned")
    if not any("dawn_kernel__feistel" in e for e in errs):
        for e in errs:
            print(e, file=sys.stderr)
        fail("the negative control went red, but not on the flipped function")
    return "PASS  the evidence-borrow check goes red on owned evidence"


def main() -> None:
    jobs = resolve_jobs()
    if jvm_only:
        with ThreadPoolExecutor(max_workers=jobs) as pool:
            f_jvm = pool.submit(leg_jvm_probe)
            f_order = pool.submit(leg_jvm_order)
            f_kernel = pool.submit(leg_jvm_kernel)
            for fut in (f_jvm, f_order, f_kernel):
                print(fut.result(), flush=True)
            print("PASS  mem contract JVM-only suite", flush=True)
        return
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        f_emit = pool.submit(leg_emit_probe)
        f_jvm = None if (dawnc or skip_jvm) else pool.submit(leg_jvm_probe)
        f_order = pool.submit(leg_core_order)
        f_kernel = pool.submit(leg_kernel_borrow)
        f_neg = pool.submit(leg_kernel_neg)

        probe_c = f_emit.result()
        f_native = pool.submit(leg_native_probe, probe_c)
        f_asan = pool.submit(leg_asan_probe, probe_c)
        f_inline = pool.submit(leg_inline_asm, probe_c)

        ordered = [f_native, f_asan, f_inline, f_order, f_kernel, f_neg]
        if f_jvm is not None:
            ordered = [f_jvm, *ordered]
        for fut in ordered:
            print(fut.result(), flush=True)
        if dawnc or skip_jvm:
            print("PASS  mem contract native suite (--dawnc/--skip-jvm: JVM probe leg skipped)", flush=True)


if __name__ == "__main__":
    main()
PY

# Domain identity is observable independently of the allocation handlers' bodies.
if [ "$jvm_only" -eq 1 ]; then
  python3 "$here/scope.py" --selftest --jvm-only
elif [ -n "$dawnc" ]; then
  python3 "$here/scope.py" --selftest --dawnc "$dawnc" --skip-jvm
elif [ "$skip_jvm" -eq 1 ]; then
  python3 "$here/scope.py" --selftest --skip-jvm
else
  python3 "$here/scope.py" --selftest
fi
