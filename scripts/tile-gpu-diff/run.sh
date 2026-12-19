#!/usr/bin/env bash
# Layer 2 GPU differential harness and incremental per-family ledger dispatcher.
#
#   ./scripts/tile-gpu-diff/run.sh --check             # CI gate: no GPU, no tileiras
#   ./scripts/tile-gpu-diff/run.sh --check-all-cards   # check sm_86, sm_90, sm_100
#   ./scripts/tile-gpu-diff/run.sh --family <k>        # run one family, update its ledger
#   ./scripts/tile-gpu-diff/run.sh --changed           # run only stale families
#   ./scripts/tile-gpu-diff/run.sh --all               # run every registered family
#   ./scripts/tile-gpu-diff/run.sh --dry ...           # run without appending ledger lines
#   ./scripts/tile-gpu-diff/run.sh --toolchain <scripts/tile-golden/toolchain*.txt> ...
#
# Each operator family lives in scripts/tile-gpu-diff/families/<family>.sh and
# writes its own append-only ledger under scripts/tile-gpu-diff/ledgers/<gpu>/<family>.txt
# keyed by two content-addressed digests (base=<shared_base_hash> family=<family_hash>).
# Historical monolithic ledgers (ledger.txt, ledger-sm90.txt, ledger-sm100.txt) are
# preserved read-only for audit history.
# shellcheck disable=SC2016
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
here="$root/scripts/tile-gpu-diff"
# shellcheck source=scripts/tile-gpu-diff/fold_verdict.sh
. "$here/fold_verdict.sh"
golden="$root/scripts/tile-golden"
default_toolchain="$golden/toolchain.txt"
toolchain="$default_toolchain"
cc_bin="${CC:-cc}"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

usage() {
  echo "usage: run.sh [--check | --check-all-cards | --family <name> | --changed | --all] [--dry] [--toolchain <scripts/tile-golden/toolchain*.txt>]" >&2
  exit 2
}

mode=all
append=yes
chosen=""
only_family=""
while [ $# -gt 0 ]; do
  case "$1" in
    --check) mode=check ;;
    --check-all-cards) mode=check-all-cards ;;
    --all) mode=all ;;
    --changed) mode=changed ;;
    --family) shift; [ $# -gt 0 ] || usage; mode=family; only_family="$1" ;;
    --family=*) mode=family; only_family="${1#--family=}" ;;
    --dry) append=no ;;
    --toolchain) shift; [ $# -gt 0 ] || usage; chosen="$1" ;;
    --toolchain=*) chosen="${1#--toolchain=}" ;;
    *) usage ;;
  esac
  shift
done

if [ -n "$chosen" ]; then
  if [ "$mode" = check ] || [ "$mode" = check-all-cards ]; then
    fail "--check / --check-all-cards use pinned repository toolchains only"
  fi
  if [ -f "$chosen" ]; then
    toolchain="$(cd "$(dirname "$chosen")" && pwd)/$(basename "$chosen")"
  elif [ -f "$root/$chosen" ]; then
    toolchain="$(cd "$(dirname "$root/$chosen")" && pwd)/$(basename "$chosen")"
  else
    fail "no such toolchain file: $chosen"
  fi
  [ "$(dirname "$toolchain")" = "$golden" ] ||
    fail "a toolchain file lives in scripts/tile-golden, and $chosen does not"
  case "$(basename "$toolchain")" in
    toolchain.txt|toolchain-*.txt) ;;
    *) fail "a toolchain file is named toolchain.txt or toolchain-<machine>.txt, and $chosen is neither" ;;
  esac
fi

tc_base="$(basename "$toolchain")"

# ---------------------------------------------------------------- --check

if [ "$mode" = check ]; then
  cd "$root"
  python3 -B "$here/inputs.py" --check-ledgers --toolchain "$tc_base" HEAD
  exit $?
fi

if [ "$mode" = check-all-cards ]; then
  cd "$root"
  python3 -B "$here/inputs.py" --check-ledgers --all-cards HEAD
  exit $?
fi

# ---------------------------------------------------------------- family selection

cd "$root"
toolchain_value() { # key
  awk -v k="$1" '$1 == k { print $2; exit }' "$toolchain"
}
want_tileiras="$(toolchain_value tileiras)"
gpu_name="$(toolchain_value gpu-name)"
pinned_driver="$(toolchain_value driver)"
if [ -z "$want_tileiras" ] || [ -z "$gpu_name" ]; then
  fail "$(basename "$toolchain") must name tileiras and gpu-name"
fi

mapfile -t all_families < <(python3 -B "$here/inputs.py" --list-families HEAD)
[ "${#all_families[@]}" -gt 0 ] || fail "families.json defines no families"

selected_families=()
case "$mode" in
  all)
    selected_families=("${all_families[@]}")
    ;;
  family)
    found=0
    for f in "${all_families[@]}"; do
      if [ "$f" = "$only_family" ]; then
        found=1
        break
      fi
    done
    [ "$found" = 1 ] || fail "unknown family '$only_family' (registered: ${all_families[*]})"
    selected_families=("$only_family")
    ;;
  changed)
    mapfile -t selected_families < <(python3 -B "$here/inputs.py" --changed --toolchain "$tc_base" HEAD)
    if [ "${#selected_families[@]}" -eq 0 ]; then
      echo "PASS  changed: all ${#all_families[@]} registered families are up to date for $gpu_name (0 to run)"
      exit 0
    fi
    echo "      changed: ${#selected_families[@]} of ${#all_families[@]} families need recording on $gpu_name: ${selected_families[*]}"
    ;;
esac

# ---------------------------------------------------------------- shared run setup

work="$(mktemp -d)"
finish() {
  if [ -n "${SCALED_EVIDENCE:-}" ]; then
    mkdir -p "$SCALED_EVIDENCE"
    find "$work" -maxdepth 1 -type f \( -name '*scaled*' -o -name 'arch.out' -o -name 'arch.err' \) \
      -exec cp {} "$SCALED_EVIDENCE/" \;
    if [ -d "$work/scaled-matrix" ]; then cp -r "$work/scaled-matrix" "$SCALED_EVIDENCE/"; fi
    (cd "$SCALED_EVIDENCE" && find . -type f ! -name SHA256SUMS -print0 | LC_ALL=C sort -z | xargs -0 sha256sum) > "$SCALED_EVIDENCE/SHA256SUMS"
  fi
  if [ -n "${NARROW_EVIDENCE:-}" ]; then
    mkdir -p "$NARROW_EVIDENCE"
    find "$work" -maxdepth 1 -type f \( -name '*.out' -o -name '*.err' -o -name '*e5m2*' -o -name '*e8m0*' -o -name 'oracle-*' -o -name '*narrow*' \) \
      -exec cp {} "$NARROW_EVIDENCE/" \;
    (cd "$NARROW_EVIDENCE" && sha256sum ./*) > "$work/narrow-sha256.txt"
    cp "$work/narrow-sha256.txt" "$NARROW_EVIDENCE/SHA256SUMS"
  fi
  rm -rf "$work"
}
trap finish EXIT

if [ "$toolchain" != "$default_toolchain" ]; then
  for key in bytecode tileiras; do
    mine="$(awk -v k="$key" '$1 == k { print $2; exit }' "$toolchain")"
    theirs="$(awk -v k="$key" '$1 == k { print $2; exit }' "$default_toolchain")"
    [ "$mine" = "$theirs" ] ||
      fail "$(basename "$toolchain") says $key $mine and toolchain.txt says $theirs: a machine chooses its card, not its toolchain"
  done
  [ -z "$(awk '$1 == "wheel" { print }' "$toolchain")" ] ||
    fail "$(basename "$toolchain") carries a wheel line: the wheels are pinned in toolchain.txt, which is the only file install-tileiras.sh reads"
fi

device_cap="$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | sed -n 1p | tr -d ' ' || true)"
if [ -n "$device_cap" ]; then
  device_gpu_name="sm_$(printf '%s' "$device_cap" | tr -d '.')"
  [ "$device_gpu_name" = "$gpu_name" ] ||
    fail "$(basename "$toolchain") says gpu-name $gpu_name and nvidia-smi reports compute_cap $device_cap, which is $device_gpu_name: this is another machine's toolchain file"
  echo "      gpu-name: $gpu_name ($(basename "$toolchain")); nvidia-smi compute_cap $device_cap"
else
  echo "      gpu-name: $gpu_name ($(basename "$toolchain")); nvidia-smi has no compute_cap to hold it against"
fi

tileiras="${TILEIRAS:-}"
if [ -z "$tileiras" ]; then
  tileiras="$("$golden/install-tileiras.sh" "${TILEIRAS_DIR:-$HOME/.cache/dawn-tileiras}")"
fi
[ -x "$tileiras" ] || fail "tileiras is not executable: $tileiras"
"$tileiras" --version > "$work/tileiras.version" 2>&1 || fail "tileiras --version failed"
grep -q "V${want_tileiras}\b" "$work/tileiras.version" ||
  { cat "$work/tileiras.version" >&2; fail "tileiras is not the pinned ${want_tileiras} (toolchain.txt)"; }

asm_probe="--gpu-name,$gpu_name o0=-"
echo "      assemble with: tileiras --gpu-name $gpu_name (default O3, tileiras $want_tileiras)"

driver="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | sed -n 1p | tr -d ' ' || true)"
[ -n "$driver" ] || driver=none
echo "      driver: $driver (nvidia-smi); $(basename "$toolchain") says $pinned_driver"

arch_level() { # sm_NNN
  printf '%s' "${1#sm_}"
}

assemble_golden() { # kernel, tilebc, cubin
  "$tileiras" --gpu-name "$gpu_name" -o "$3" "$2" > "$work/assemble.log" 2>&1 ||
    { cat "$work/assemble.log" >&2; fail "tileiras refused $2"; }
  ! grep -q '^error:' "$work/assemble.log" ||
    { cat "$work/assemble.log" >&2; fail "tileiras exited 0 but refused $2"; }
  [ "$(head -c 4 "$3" | od -An -tx1 | tr -d ' \n')" = 7f454c46 ] ||
    fail "tileiras wrote no ELF cubin for $1"
}

verdict_of() { # transcript
  sed -n 's/^tile-gpu-diff: //p' "$1" | tail -n 1
}

device_timeout="${DEVICE_TIMEOUT:-300}"
exec 9>&2
device() { # program, args...
  local rc=0
  timeout -k 5 "$device_timeout" "$@" || rc=$?
  if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then
    echo "tile-gpu-diff: launch:timeout"
    echo "FAIL: $1 ran past ${device_timeout}s and was killed; the device was not asked again" >&9
    exit 1
  fi
  return "$rc"
}

shared_runtime_ready=0
ensure_shared_runtime() {
  if [ "$shared_runtime_ready" = 1 ]; then
    return 0
  fi
  "$root/bin/dawn" --version > /dev/null
  asm_proj="$work/proj-asm"
  mkdir -p "$asm_proj/src"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  cat > "$asm_proj/dawn.toml" <<TOML
schema = 1
name = "tile_scaled_producer"

[deps]
tileir = "$root/packages/tileir"
tileref = "$root/packages/tileref"
TOML
  rt_obj="$work/dawn_rt.o"
  "$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
    -I "$root/runtime/c" -c -o "$rt_obj" "$root/runtime/c/dawn_rt.c" ||
    fail "the C runtime does not compile"
  shared_runtime_ready=1
}

# Build or refresh a per-family recording project for families declaring their
# own `kernel_source` under `scripts/tile-golden/families/<k>/kernels.dawn`.
# Sets `fam_ksrc` and `fam_proj` (for monolithic families, reuses `$asm_proj`).
prepare_family_proj() { # family
  local fam="$1"
  fam_ksrc="$(python3 -B "$here/inputs.py" --kernel-source "$fam" HEAD)"
  if [ "$fam_ksrc" = "scripts/tile-golden/kernels.dawn" ]; then
    fam_proj="$asm_proj"
    cp "$golden/kernels.dawn" "$fam_proj/src/main.dawn"
    return 0
  fi
  fam_proj="$work/proj-fam-$fam"
  rm -rf "$fam_proj"
  mkdir -p "$fam_proj/src"
  cp "$root/$fam_ksrc" "$fam_proj/src/main.dawn"
  local fdir sib
  fdir="$(dirname "$root/$fam_ksrc")"
  for sib in "$fdir"/*.dawn; do
    [ -f "$sib" ] || continue
    [ "$(basename "$sib")" = "kernels.dawn" ] && continue
    cp "$sib" "$fam_proj/src/$(basename "$sib")"
  done
  cat > "$fam_proj/dawn.toml" <<TOML
schema = 1
name = "tile_family_${fam}"

[deps]
tileir = "$root/packages/tileir"
tileref = "$root/packages/tileref"
TOML
}

# Apply one kernel mutant to `fam_proj` for family <fam>, supporting both
# `scripts/tile-golden/kernels.dawn` and `scripts/tile-golden/families/<k>/*.dawn`.
mutate_family_proj() { # family, mutant, variant-dir
  local fam="$1" m="$2" variant="$3"
  prepare_family_proj "$fam"
  rm -rf "$variant"
  local rels rel
  rels="$(python3 -B - "$golden/mutate.py" "$m" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("_tg_mut", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
edits = mod.MUTATIONS.get(sys.argv[2])
if not edits:
    raise SystemExit(f"unknown mutation: {sys.argv[2]}")
seen = []
for rel, _old, _new in edits:
    if rel not in seen:
        seen.append(rel)
print("\n".join(seen))
PY
)" || fail "$fam: failed to resolve mutant $m target paths"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    mkdir -p "$variant/$(dirname "$rel")"
    cp "$root/$rel" "$variant/$rel"
  done <<< "$rels"
  python3 "$golden/mutate.py" "$m" "$variant"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    if [ "$rel" = "$fam_ksrc" ]; then
      cp "$variant/$rel" "$fam_proj/src/main.dawn"
    else
      cp "$variant/$rel" "$fam_proj/src/$(basename "$rel")"
    fi
  done <<< "$rels"
}

build_native() { # std-dir, bin, program (default vadd_diff.dawn)
  local program="${3:-$here/vadd_diff.dawn}"
  local proj="$2.proj"
  rm -rf "$proj"
  mkdir -p "$proj/src"
  cp "$program" "$proj/src/main.dawn"
  cp "$here/rounding.dawn" "$proj/src/rounding.dawn"
  cat > "$proj/dawn.toml" <<TOML
schema = 1
name = "tile_gpu_diff"

[deps]
tileref = "$root/packages/tileref"
TOML
  "$root/bin/dawn" __emitc --std "$1" "$proj" -o "$2.c" > "$2.emit" 2>&1 ||
    { cat "$2.emit" >&2; fail "native emit failed for $program against $1"; }
  "$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
    -I "$root/runtime/c" -o "$2" "$2.c" "$rt_obj" -lm > "$2.cc" 2>&1 ||
    { cat "$2.cc" >&2; fail "native compile failed for $program against $1"; }
}

append_family_ledger() { # family, verdict, summary
  local fam="$1" fverdict="$2" fsummary="$3"
  if [ "$append" = no ]; then
    echo "      --dry: ledger[$gpu_name/$fam] not written (would record: $fverdict)"
    return 0
  fi
  [ "$pinned_driver" = "$driver" ] ||
    fail "$(basename "$toolchain") says driver $pinned_driver and nvidia-smi says $driver: the run must use its exact recorded device identity; a ledger update records an actual run"
  local dirty
  dirty="$(python3 -B "$here/inputs.py" --dirty-for "$fam" --toolchain "$tc_base")"
  [ -z "$dirty" ] ||
    { printf '%s\n' "$dirty" >&2; fail "inputs for family $fam have uncommitted changes: commit first before recording ledger[$gpu_name/$fam]"; }
  local commit base_d fam_d today ledger_dir ledger_file tmp_file line
  commit="$(git rev-parse --short=12 HEAD)"
  base_d="$(python3 -B "$here/inputs.py" --shared-base --toolchain "$tc_base" HEAD)"
  fam_d="$(python3 -B "$here/inputs.py" --family "$fam" HEAD)"
  today="$(date -u +%F)"
  ledger_dir="$here/ledgers/$gpu_name"
  ledger_file="$ledger_dir/$fam.txt"
  mkdir -p "$ledger_dir"
  tmp_file="$work/ledger-${gpu_name}-${fam}.tmp"
  if [ -f "$ledger_file" ]; then
    cp "$ledger_file" "$tmp_file"
  else
    cat > "$tmp_file" <<HDR
# GPU layer-2 incremental ledger for family $fam on $gpu_name ($tc_base).
# Format: <commit12> <YYYY-MM-DD> <driver> <tileiras> <gpu-name> <verdict> # base=<12hex> family=<12hex> <summary>
HDR
  fi
  line="$commit $today $driver $want_tileiras $gpu_name $fverdict # base=$base_d family=$fam_d $fsummary"
  printf '%s\n' "$line" >> "$tmp_file"
  mv -f "$tmp_file" "$ledger_file"
  echo "      ledger[$gpu_name/$fam]: appended: $line"
}

# ---------------------------------------------------------------- dispatch

for fam in "${selected_families[@]}"; do
  fam_floor="$(python3 -B "$here/inputs.py" --arch-floor "$fam" HEAD)"
  family_verdict=""
  family_summary=""
  if [ "$(arch_level "$gpu_name")" -lt "$(arch_level "$fam_floor")" ]; then
    family_verdict="skipped:arch_floor@${fam_floor}"
    family_summary="skipped:arch_floor@${fam_floor} asm=$asm_probe"
    echo "SKIP  family $fam: $gpu_name < declared arch_floor $fam_floor"
  else
    fam_script="$here/families/$fam.sh"
    [ -f "$fam_script" ] || fail "missing family runner: $fam_script"
    ensure_shared_runtime
    # shellcheck disable=SC1090
    . "$fam_script"
    [ -n "$family_verdict" ] || fail "family runner $fam_script did not set family_verdict"
  fi
  append_family_ledger "$fam" "$family_verdict" "$family_summary"
done

echo "tile-gpu-diff: pass"
