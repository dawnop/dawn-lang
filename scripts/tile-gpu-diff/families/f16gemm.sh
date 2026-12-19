# GPU layer-2 f16gemm family runner (sourced by scripts/tile-gpu-diff/run.sh).
# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154

# F16-input / F32-accumulator GEMM. Run executable faults before the clean
# host path; each fault has a named oracle and an unaffected control.
f16gemm_record() { # output directory
  local out="$1" k
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --f16gemm-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "f16gemm recording failed"; }
  for k in "$out"/*.tilebc; do
    assemble_golden "$(basename "$k" .tilebc)" "$k" "${k%.tilebc}.cubin"
  done
}
build_native "$root/std" "$work/f16gemm.bin" "$here/f16gemm_diff.dawn"
for m in f16gemm-acc-f16 f16gemm-k-floor f16gemm-bias-after-convert f16gemm-relu-before-bias f16gemm-scale-dropped f16gemm-no-pad f16gemm-out-roundup f16gemm-bias-short; do
  variant="$work/$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  f16gemm_record "$work/$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rc=0
  device "$work/f16gemm.bin" "$gpu_name" "$work/$m-out" > "$work/$m-out/device.out" 2> "$work/$m-out/device.err" || rc=$?
  cat "$work/$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/$m-out/device.out")" = fail ] ||
    { cat "$work/$m-out/device.err" >&2; fail "$m did not fail numerically"; }
  case "$m" in
    f16gemm-acc-f16) red='f16gemm accumulator'; green='' ;;
    f16gemm-k-floor) red='f16gemm shape=4 301x203x299 identity'; green='f16gemm shape=0 256x256x256 identity' ;;
    f16gemm-scale-dropped) red='f16gemm shape=4 301x203x299 scale'; green='f16gemm shape=4 301x203x299 bias' ;;
    *) red='f16gemm shape=4 301x203x299 bias'; green='f16gemm shape=4 301x203x299 identity' ;;
  esac
  grep -q "^FAIL $red " "$work/$m-out/device.out" || fail "$m missed $red"
  if [ -n "$green" ]; then
    grep -q "^PASS $green " "$work/$m-out/device.out" || fail "$m broke $green"
  fi
  if [ "$m" = f16gemm-out-roundup ]; then
    grep -Eq '^FAIL f16gemm shape=4 .* bias .*sentinel=[1-9]' "$work/$m-out/device.out" || fail "$m missed sentinels"
  fi
  if [ "$m" = f16gemm-bias-short ]; then
    python3 - "$work/$m-out/device.out" <<'PYORACLE'
import re, sys
text = open(sys.argv[1]).read()
for q, m in [(0,256),(1,301),(2,256),(3,256),(4,301),(5,64)]:
    match = re.search(rf'^FAIL f16gemm shape={q} .* bias different=(\d+) sentinel=0 last-column=(\d+) nonfinite=0 ', text, re.M)
    if not match or not 0 < int(match[1]) == int(match[2]) <= m:
        raise SystemExit('bias-short must change only the final column')
PYORACLE
  fi
  echo "PASS  mutant: $m (legal F16 GEMM cubins rejected by $red)"
done
f16gemm_record "$work/f16gemm"
rc=0
device "$work/f16gemm.bin" "$gpu_name" "$work/f16gemm" > "$work/f16gemm.out" 2> "$work/f16gemm.err" || rc=$?
cat "$work/f16gemm.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/f16gemm.out")" = pass ] ||
  { cat "$work/f16gemm.err" >&2; fail "f16gemm independent reference disagreed"; }
echo "PASS  f16gemm: typed host launches, exact lattice and fixed general tolerance on $gpu_name"

family_verdict=pass
family_summary="f16gemm:$(sed -n 's/^tiers //p' "$work/f16gemm.out" | tail -n 1) asm=$asm_probe"
