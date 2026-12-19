#!/usr/bin/env bash
# Three pieces retain every public fixture; all four run complete private oracles.
# The required union checks actual successful completions against all matrices.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
# shellcheck source=scripts/mutant-coverage/shard.sh
source "$root/scripts/mutant-coverage/shard.sh"
# shellcheck source=scripts/syntax-pool/pool.sh
source "$root/scripts/syntax-pool/pool.sh"

dawnc="${DAWNC_BIN:-}"
passthrough_args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "syntax-pool: --dawnc requires a path" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "syntax-pool: --dawnc requires a path" >&2; exit 2; }
      shift
      ;;
    *)
      passthrough_args+=("$1")
      shift
      ;;
  esac
done

if [ -n "$dawnc" ]; then
  if [ ! -f "$root/scripts/native_driver_contract.sh" ]; then
    echo "syntax-pool: missing native_driver_contract.sh" >&2
    exit 2
  fi
  # shellcheck source=scripts/native_driver_contract.sh
  source "$root/scripts/native_driver_contract.sh"
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
  export DAWNC_BIN="$dawnc"
fi

shard_parse "${passthrough_args[@]}"
if [ "$shard_total" != 4 ] || [ -n "$shard_plan" ] || [ "${#shard_rest[@]}" -ne 2 ] ||
    [ "${shard_rest[0]:-}" != --plan-id ] || [[ ! "${shard_rest[1]:-}" =~ ^[0-9a-f]{64}$ ]]; then
  echo 'usage: syntax-pool/run.sh [--dawnc PATH] --shard I/4 --plan-id SHA256' >&2
  exit 2
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/syntax-pool.XXXXXX")
cleanup() {
  local status=$?
  syntax_pool_cleanup "$status" || status=$?
  if [ "$status" -ne 0 ]; then
    echo "syntax failure artifacts: $work" >&2
  else
    rm -rf "$work"
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'syntax_pool_signal 129' HUP
trap 'syntax_pool_signal 130' INT
trap 'syntax_pool_signal 143' TERM
syntax_pool_prepare "$work" "${shard_rest[1]}"

# Warm the host launcher once and share the resolved JDK + verified embedded
# std state across all child harnesses (skipped in native --dawnc mode and in
# plan_test.py's mock tree, which intentionally omits bin/dawn).
if [ -n "$dawnc" ]; then
  cc_bin="${CC:-cc}"
  shared_cc_cache="${SYNTAX_POOL_OBJ_CACHE:-${DAWN_MUTANT_CC_CACHE:-$work/mutant-cc-cache}}"
  mkdir -p "$shared_cc_cache"
  export SYNTAX_POOL_OBJ_CACHE="$shared_cc_cache"
  export DAWN_MUTANT_CC_CACHE="$shared_cc_cache"
  rt_obj_o0="$work/dawn_rt_o0.o"
  rt_obj_o2="$work/dawn_rt_o2.o"
  CC="$cc_bin" python3 -B "$root/scripts/cc-mutant-units.py" \
    --opt O0 --runtime "$root/runtime/c" --compile-rt-obj "$rt_obj_o0"
  CC="$cc_bin" python3 -B "$root/scripts/cc-mutant-units.py" \
    --opt O2 --runtime "$root/runtime/c" --compile-rt-obj "$rt_obj_o2"
elif [ -z "${DAWN_BIN:-}" ] && [ -x "$root/bin/dawn" ]; then
  DAWN_SEED_CHAIN=jar "$root/bin/dawn" --version > /dev/null
  DAWN_SYNTAX_POOL_JAVA="$(DAWN_SEED_CHAIN=jar DAWN_LAUNCHER_PRINT_JAVA=1 "$root/bin/dawn")"
  export DAWN_SYNTAX_POOL_JAVA
  if python3 -B - "$root" <<'PY'
import importlib.util
from pathlib import Path
import sys

root = Path(sys.argv[1])
std_dir = root / "std"
embed_path = root / "selfhost" / "src" / "embed" / "stdsrc.dawn"
gen_path = root / "scripts" / "gen-stdsrc.py"
if not (std_dir / "modules.txt").is_file() or not embed_path.is_file() or not gen_path.is_file():
    sys.exit(1)
spec = importlib.util.spec_from_file_location("_syntax_pool_gen_stdsrc", gen_path)
gen = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gen)
gen.STD = std_dir
idx_text = (std_dir / "modules.txt").read_text(encoding="utf-8")
names = gen.index_names(idx_text)
files = ["modules.txt"] + [n + ".dawn" for n in names]
embed_text = embed_path.read_text(encoding="utf-8")
for fname in files:
    fpath = std_dir / fname
    if not fpath.is_file():
        sys.exit(1)
    snippet = f'name == "{fname}" {{\n    Some("{gen.esc(fpath.read_text(encoding="utf-8"))}")'
    if len(embed_text.split(snippet, 1)) != 2:
        sys.exit(1)
if len(embed_text.split(f'"{gen.esc(gen.moved_rows(names))}"', 1)) != 2:
    sys.exit(1)
PY
  then
    export DAWN_SYNTAX_POOL_STD_EMBEDDED=1
  else
    export DAWN_SYNTAX_POOL_STD_EMBEDDED=0
  fi
fi

if [ "$shard_index" -le 3 ]; then
  # Run the three independent public fixture suites concurrently, then replay
  # outputs and enforce exact failing exit codes in declaration order before
  # any private worker lane starts.
  pub_harnesses=(syntax-small-contract pattern-or-contract for-pattern-contract)
  pub_pids=()
  for h in "${pub_harnesses[@]}"; do
    (
      set +e
      case "$h" in
        syntax-small-contract)
          if [ -n "$dawnc" ]; then
            "$root/scripts/syntax-small-contract/run.sh" --dawnc "$dawnc" --fixtures-only
          else
            "$root/scripts/syntax-small-contract/run.sh" --fixtures-only
          fi
          ;;
        pattern-or-contract)
          if [ -n "$dawnc" ]; then
            "$root/scripts/pattern-or-contract/run.sh" --dawnc "$dawnc" --fixtures-only
          else
            "$root/scripts/pattern-or-contract/run.sh" --fixtures-only
          fi
          ;;
        for-pattern-contract)
          if [ -n "$dawnc" ]; then
            "$root/scripts/for-pattern-contract/run.sh" --dawnc "$dawnc" --fixtures-only
          else
            "$root/scripts/for-pattern-contract/run.sh" --fixtures-only
          fi
          ;;
      esac > "$work/pub-$h.out" 2> "$work/pub-$h.err"
      printf '%s\n' "$?" > "$work/pub-$h.rc"
    ) &
    pub_pids+=("$!")
  done
  for pid in "${pub_pids[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
  for h in "${pub_harnesses[@]}"; do
    printf 'BEGIN syntax public %s\n' "$h"
    if [ -s "$work/pub-$h.out" ]; then cat "$work/pub-$h.out"; fi
    if [ -s "$work/pub-$h.err" ]; then cat "$work/pub-$h.err" >&2; fi
    pub_rc="$(cat "$work/pub-$h.rc" 2>/dev/null || echo 1)"
    if [ "$pub_rc" -ne 0 ]; then
      exit "$pub_rc"
    fi
    printf '%s\n' "$h" >> "$syntax_pool_dir/public"
    printf 'END syntax public %s\n' "$h"
  done
fi
syntax_pool_case() {
  case "$1" in
    syntax-small-contract)
      if [ -n "$dawnc" ]; then
        DAWN_MUTANT_RT_OBJ="$rt_obj_o0" DAWN_SYNTAX_SMALL_JOBS=1 \
          "$root/scripts/syntax-small-contract/run.sh" --dawnc "$dawnc" --case-only "$2"
      else
        "$root/scripts/syntax-small-contract/run.sh" --case-only "$2"
      fi
      ;;
    pattern-or-contract)
      if [ -n "$dawnc" ]; then
        DAWN_MUTANT_RT_OBJ="$rt_obj_o2" DAWN_PATTERN_OR_JOBS=1 \
          "$root/scripts/pattern-or-contract/run.sh" --dawnc "$dawnc" --case-only "$2"
      else
        "$root/scripts/pattern-or-contract/run.sh" --case-only "$2"
      fi
      ;;
    for-pattern-contract)
      if [ -n "$dawnc" ]; then
        DAWN_MUTANT_RT_OBJ="$rt_obj_o2" DAWN_FOR_PATTERN_JOBS=1 \
          "$root/scripts/for-pattern-contract/run.sh" --dawnc "$dawnc" --case-only "$2"
      else
        "$root/scripts/for-pattern-contract/run.sh" --case-only "$2"
      fi
      ;;
    *) echo 'FAIL: unknown complete syntax oracle' >&2; return 2 ;;
  esac
}
mkdir "$work/cases"
export TMPDIR="$work/cases"
syntax_pool_run syntax_pool_case
echo 'PASS  complete syntax piece'
