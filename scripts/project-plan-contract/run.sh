#!/usr/bin/env bash
# ProjectPlan capture contracts. Both negative controls compile private
# selfhost trees first, then fail only after their owning behavior is exercised.

set -euo pipefail

# JAR build or JVM artifact oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"

dawnc="${DAWNC_BIN:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: run.sh [--dawnc <native dawnc>]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: run.sh [--dawnc <native dawnc>]" >&2; exit 2; }
      shift
      ;;
    *)
      echo "usage: run.sh [--dawnc <native dawnc>]" >&2
      exit 2
      ;;
  esac
done

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
  dawn="$dawnc"
else
  dawn="$root/bin/dawn"
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/dawn-project-plan-contract.XXXXXX")
trap 'rm -rf "$work"' EXIT

strip_java_deps() {
  python3 - "$1" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
out = []
skipping = False
for line in p.read_text(encoding="utf-8").splitlines(True):
    s = line.strip()
    if s.startswith("["):
        skipping = (s == "[java-deps]")
    if not skipping:
        out.append(line)
p.write_text("".join(out), encoding="utf-8")
PY
}

build_native_compiler() {
  local selfhost_dir=$1 out_bin=$2 log_file=$3
  local c_dir="$out_bin.units"
  rm -rf "$c_dir"
  strip_java_deps "$selfhost_dir/dawn.toml"
  local entry="$selfhost_dir/src/nmain.dawn"
  if ! "$dawnc" emitc "$entry" --split "$c_dir" --std "$root/std" > "$log_file" 2>&1; then
    return 1
  fi
  python3 - "$c_dir" "$root/runtime/c" "$out_bin" >> "$log_file" 2>&1 <<'PY'
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import subprocess
import sys
import tempfile

units_dir = Path(sys.argv[1])
rt_dir = Path(sys.argv[2])
out_bin = sys.argv[3]
cc = os.environ.get("CC") or "cc"
raw_jobs = os.environ.get("CC_JOBS")
if raw_jobs:
    jobs = max(1, int(raw_jobs))
else:
    avail = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
    jobs = max(1, min(avail, 4))

srcs = sorted(units_dir.glob("tu*.c"))
if not srcs:
    srcs = [units_dir / "main.c"]
srcs.append(rt_dir / "dawn_rt.c")

flags = [
    "-std=c11", "-Wno-parentheses-equality", "-O0", "-fwrapv", "-fexceptions",
    "-fno-strict-aliasing", "-ffp-contract=off", "-pthread",
    "-I", str(units_dir), "-I", str(rt_dir),
]

with tempfile.TemporaryDirectory(prefix="dawn-native-mutant-cc-") as objdir:
    items = [(p.stat().st_size, idx, str(p), os.path.join(objdir, f"{idx:03d}.o"))
             for idx, p in enumerate(srcs)]

    def compile_one(item):
        _, _, src, obj = item
        return subprocess.run([cc] + flags + ["-c", src, "-o", obj]).returncode

    with ThreadPoolExecutor(max_workers=min(jobs, len(items))) as pool:
        rcs = list(pool.map(compile_one, sorted(items, reverse=True)))
    for rc in rcs:
        if rc != 0:
            sys.exit(rc)

    objs = [obj for _, _, _, obj in sorted(items, key=lambda item: item[1])]
    link = subprocess.run([cc] + flags + ["-o", out_bin] + objs + ["-lm"])
    sys.exit(link.returncode)
PY
}

fail() {
  echo "project-plan-contract: $*" >&2
  exit 1
}

# The anchors live in mutate.py, one registered mutation per mutant name, so
# mutation-anchor-preflight.py proves each one matches exactly once before any
# build, not only when this script reaches that mutant.
mutate() { # <mutation> <tree-root>
  python3 "$here/mutate.py" "$1" "$2"
}

setup_captured_fixture() {
  local fixture=$1
  mkdir -p "$fixture/app/src" "$fixture/a/src" "$fixture/b/src"
  cat > "$fixture/app/dawn.toml" <<'EOF'
schema = 1
name = "app"

[deps]
dep = "../a"
EOF
  cat > "$fixture/app/src/main.dawn" <<'EOF'
use dep/api
pub fn main() -> Unit !io = println(api.alpha())
EOF
  cat > "$fixture/app/src/bad-name.dawn" <<'EOF'
pub fn bad() -> Int = 0
EOF
  cat > "$fixture/a/dawn.toml" <<'EOF'
schema = 1
name = "pkg_a"
EOF
  cat > "$fixture/a/src/api.dawn" <<'EOF'
pub fn alpha() -> Int = 1
EOF
  cat > "$fixture/b/dawn.toml" <<'EOF'
schema = 1
name = "pkg_b"
EOF
  cat > "$fixture/b/src/api.dawn" <<'EOF'
pub fn beta() -> Int = 2
EOF
}

run_probe() {
  local project=$1 fixture=$2 out_artifact=$3
  if [ -n "$dawnc" ]; then
    "$dawnc" build -O0 "$project" -o "$out_artifact" --std "$root/std"
    DAWN_PROJECT_PLAN_FIXTURE="$fixture" "$out_artifact"
  else
    "$dawn" build "$project" -o "$out_artifact" --std "$root/std"
    DAWN_PROJECT_PLAN_FIXTURE="$fixture" \
      java -XX:-UsePerfData -Xss512m -Xmx2g -jar "$out_artifact"
  fi
}

setup_captured_fixture "$work/captured-baseline"
if [ -n "$dawnc" ]; then
  baseline_tree="$work/baseline-tree"
  mkdir -p "$baseline_tree/scripts/project-plan-contract"
  cp -R "$root/selfhost" "$baseline_tree/selfhost"
  cp -R "$root/compiler-plan" "$baseline_tree/compiler-plan"
  ln -s "$root/packages" "$baseline_tree/packages"
  cp -R "$here/captured-probe" "$baseline_tree/scripts/project-plan-contract/captured-probe"
  strip_java_deps "$baseline_tree/selfhost/dawn.toml"
  run_probe "$baseline_tree/scripts/project-plan-contract/captured-probe" \
    "$work/captured-baseline" "$work/captured-bin"
  python3 "$here/completion.py" "$dawnc" lsp
else
  run_probe "$here/captured-probe" "$work/captured-baseline" "$work/captured.jar"
  python3 "$here/completion.py" "$dawn" lsp
fi

loader_mutant="$work/loader-mutant"
mkdir -p "$loader_mutant"
cp -R "$root/selfhost" "$loader_mutant/selfhost"
cp -R "$root/compiler-plan" "$loader_mutant/compiler-plan"
ln -s "$root/packages" "$loader_mutant/packages"
# The probe keeps the path it has in the checkout, so its manifest's
# `../../../selfhost` resolves to this mutant's compiler as written.
loader_probe="$loader_mutant/scripts/project-plan-contract/captured-probe"
mkdir -p "$(dirname "$loader_probe")"
cp -R "$here/captured-probe" "$loader_probe"
mutate fresh-replan-loader "$loader_mutant"

setup_captured_fixture "$work/captured-loader-mutant"
if [ -n "$dawnc" ]; then
  strip_java_deps "$loader_mutant/selfhost/dawn.toml"
  if ! "$dawnc" build -O0 "$loader_probe" -o "$work/loader-mutant-bin" \
      --std "$root/std" > "$work/loader-mutant-build.out" 2>&1; then
    cat "$work/loader-mutant-build.out" >&2
    fail "fresh-replan loader mutant did not compile"
  fi
  if DAWN_PROJECT_PLAN_FIXTURE="$work/captured-loader-mutant" \
      "$work/loader-mutant-bin" > "$work/loader-mutant.out" 2>&1; then
    fail "fresh-replan loader mutant stayed green"
  fi
else
  if ! "$dawn" build "$loader_probe" -o "$work/loader-mutant.jar" \
      --std "$root/std" > "$work/loader-mutant-build.out" 2>&1; then
    cat "$work/loader-mutant-build.out" >&2
    fail "fresh-replan loader mutant did not compile"
  fi
  if DAWN_PROJECT_PLAN_FIXTURE="$work/captured-loader-mutant" \
      java -XX:-UsePerfData -Xss512m -Xmx2g -jar "$work/loader-mutant.jar" \
      > "$work/loader-mutant.out" 2>&1; then
    fail "fresh-replan loader mutant stayed green"
  fi
fi
if ! grep -Fq "captured plan did not retain dependency A" "$work/loader-mutant.out"; then
  cat "$work/loader-mutant.out" >&2
  fail "fresh-replan loader mutant missed its captured-plan boundary"
fi
echo "PASS  fresh-replan loader mutant compiles and turns captured-plan red"

completion_mutant="$work/completion-mutant"
mkdir -p "$completion_mutant"
cp -R "$root/selfhost" "$completion_mutant/selfhost"
cp -R "$root/compiler-plan" "$completion_mutant/compiler-plan"
ln -s "$root/packages" "$completion_mutant/packages"
mutate fresh-completion "$completion_mutant"
if [ -n "$dawnc" ]; then
  if ! build_native_compiler "$completion_mutant/selfhost" \
      "$work/completion-mutant-dawnc" "$work/completion-mutant-build.out"; then
    cat "$work/completion-mutant-build.out" >&2
    fail "fresh-completion mutant did not compile"
  fi
  if python3 "$here/completion.py" "$work/completion-mutant-dawnc" lsp \
      > "$work/completion-mutant.out" 2>&1; then
    fail "fresh-completion mutant stayed green"
  fi
else
  if ! "$dawn" build "$completion_mutant/selfhost" -o "$work/completion-mutant.jar" \
      --std "$root/std" > "$work/completion-mutant-build.out" 2>&1; then
    cat "$work/completion-mutant-build.out" >&2
    fail "fresh-completion mutant did not compile"
  fi
  if python3 "$here/completion.py" \
      java -XX:-UsePerfData -Xss512m -Xmx2g -jar "$work/completion-mutant.jar" lsp \
      > "$work/completion-mutant.out" 2>&1; then
    fail "fresh-completion mutant stayed green"
  fi
fi
if ! grep -Fq "CAPTURED_SESSION_MISMATCH" "$work/completion-mutant.out"; then
  cat "$work/completion-mutant.out" >&2
  fail "fresh-completion mutant missed its session-consistency boundary"
fi
echo "PASS  fresh-completion mutant compiles and turns completion consistency red"

echo "project-plan-contract: OK"
