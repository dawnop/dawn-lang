# GPU layer-2 rmsnorm family runner (sourced by scripts/tile-gpu-diff/run.sh).
# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154

# Mixed-precision RMSNorm and fused residual+RMSNorm (GPU P0 N3). The contract
# holds F32 reduction, IEEE nearest-even sqrt/div, exact dim denominator,
# PadZero tail masking and single narrow output conversion against an
# independent host oracle. Every plan's block and out_tile arrive from the
# recorder's receipt.
rmsnorm_record() { # output directory; fills rmsnorm_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --rmsnorm-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "rmsnorm recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "rmsnorm recording reported no kernel count"
  rmsnorm_args=()
  for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    rmsnorm_args+=("$out/$k.cubin" $(sed -n "s/^plan $k //p" "$out/record.out"))
  done
  [ "${#rmsnorm_args[@]}" = "$((5 * count))" ] ||
    fail "rmsnorm recording named plans for $((${#rmsnorm_args[@]} / 5)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/rmsnorm.bin" "$here/rmsnorm_diff.dawn"
rmsnorm_record "$work/rmsnorm-ref"
for m in rmsnorm-div-padded-d rmsnorm-drop-eps rmsnorm-eps-outside-sqrt rmsnorm-narrow-acc \
  rmsnorm-drop-gamma rmsnorm-early-narrow rmsnorm-drop-residual rmsnorm-out-roundup \
  rmsnorm-pad-posinf rmsnorm-no-pad rmsnorm-use-rsqrt; do
  variant="$work/rms-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rmsnorm_record "$work/rms-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  if [ "$m" = rmsnorm-no-pad ]; then
    moved=0
    for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$work/rmsnorm-ref/record.out"); do
      cmp -s "$work/rmsnorm-ref/$k.tilebc" "$work/rms-$m-out/$k.tilebc" || moved=1
    done
    [ "$moved" = 1 ] || fail "$m left every RMSNorm .tilebc unchanged on $gpu_name: the mutation did not compile"
  fi
  rc=0
  device "$work/rmsnorm.bin" "$gpu_name" "${rmsnorm_args[@]}" > "$work/rms-$m-out/device.out" 2> "$work/rms-$m-out/device.err" || rc=$?
  cat "$work/rms-$m-out/device.out"
  if [ "$m" = rmsnorm-no-pad ]; then
    if [ "$rc" != 0 ] && [ "$(verdict_of "$work/rms-$m-out/device.out")" = fail ]; then
      grep -Eq '^FAIL rmsnorm (pure|fused) .* shape=(0|1|3|7) ' "$work/rms-$m-out/device.out" ||
        { cat "$work/rms-$m-out/device.err" >&2; fail "$m failed without naming a tail shape on $gpu_name"; }
      grep -q '^PASS rmsnorm pure bf16->f32 shape=2 65x256 e1 ' "$work/rms-$m-out/device.out" ||
        fail "$m broke dim=256 control on $gpu_name"
      echo "PASS  mutant: $m (tail shape read poison sentinel on $gpu_name)"
    elif [ "$rc" = 0 ] && [ "$(verdict_of "$work/rms-$m-out/device.out")" = pass ]; then
      echo "SKIP  mutant: $m (.tilebc moved on $gpu_name but boundary-load codegen masked NoPadding; rmsnorm-pad-posinf holds padding to a hard numeric fail on every card)"
    else
      cat "$work/rms-$m-out/device.err" >&2
      fail "$m produced neither a clean pass nor a named tail fail on $gpu_name"
    fi
    continue
  fi
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/rms-$m-out/device.out")" = fail ] ||
    { cat "$work/rms-$m-out/device.err" >&2; fail "$m did not fail numerically on the RMSNorm corpus"; }
  case "$m" in
    rmsnorm-div-padded-d)
      reds=("rmsnorm pure bf16->f32 shape=1 3x255 e1" "rmsnorm pure bf16->f32 shape=3 17x257 e1" "rmsnorm pure bf16->f32 shape=4 8x3072 e1" "rmsnorm pure bf16->f32 shape=6 4x5120 e1")
      greens=("rmsnorm pure bf16->f32 shape=2 65x256 e1" "rmsnorm pure bf16->f32 shape=5 4x4096 e1") ;;
    rmsnorm-drop-eps)
      reds=("rmsnorm pure bf16->f32 shape=1 3x255 e1" "rmsnorm pure bf16->f32 shape=1 3x255 e2")
      greens=() ;;
    rmsnorm-eps-outside-sqrt)
      reds=("rmsnorm pure bf16->f32 shape=1 3x255 e1" "rmsnorm fused bf16->f32 shape=1 3x255 e2")
      greens=() ;;
    rmsnorm-narrow-acc)
      reds=("rmsnorm pure bf16->f32 shape=3 17x257 e4" "rmsnorm pure f16->f32 shape=3 17x257 e4-overflow" "rmsnorm fused f16->f32 shape=1 3x255 e4-overflow")
      greens=("rmsnorm pure bf16->f32 shape=2 65x256 e1") ;;
    rmsnorm-drop-gamma)
      reds=("rmsnorm pure bf16->f32 shape=3 17x257 e6" "rmsnorm fused bf16->f32 shape=1 3x255 e6")
      greens=("rmsnorm pure bf16->f32 shape=3 17x257 e1") ;;
    rmsnorm-early-narrow)
      reds=("rmsnorm fused bf16->f32 shape=8 4x2 e3" "rmsnorm fused f16->f32 shape=8 4x2 e3" "rmsnorm pure bf16->bf16 shape=0 1x1 e5" "rmsnorm pure f16->f16 shape=0 1x1 e5")
      greens=("rmsnorm pure bf16->f32 shape=2 65x256 e1" "rmsnorm fused bf16->f32 shape=2 65x256 e1") ;;
    rmsnorm-drop-residual)
      reds=("rmsnorm fused bf16->f32 shape=1 3x255 e1" "rmsnorm fused bf16->f32 shape=1 3x255 e2")
      greens=("rmsnorm pure bf16->f32 shape=1 3x255 e1" "rmsnorm pure bf16->f32 shape=3 17x257 e4" "rmsnorm pure bf16->f32 shape=6 4x5120 e1") ;;
    rmsnorm-out-roundup)
      reds=("rmsnorm pure bf16->f32 shape=1 3x255 e1" "rmsnorm pure bf16->f32 shape=3 17x257 e1")
      greens=("rmsnorm pure bf16->f32 shape=2 65x256 e1") ;;
    rmsnorm-pad-posinf)
      reds=("rmsnorm pure bf16->f32 shape=0 1x1 e1" "rmsnorm pure bf16->f32 shape=1 3x255 e1" "rmsnorm pure bf16->f32 shape=3 17x257 e1" "rmsnorm pure bf16->f32 shape=7 3x1539 e1")
      greens=("rmsnorm pure bf16->f32 shape=2 65x256 e1" "rmsnorm pure bf16->f32 shape=4 8x3072 e1" "rmsnorm pure bf16->f32 shape=5 4x4096 e1" "rmsnorm pure bf16->f32 shape=6 4x5120 e1") ;;
    rmsnorm-use-rsqrt)
      reds=("rmsnorm pure f32->f32 shape=2 65x256 sqrt-div")
      greens=("rmsnorm pure f32->f32 shape=2 65x256 e1") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/rms-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/rms-$m-out/device.out" || fail "$m broke $want"
  done
  if [ "$m" = rmsnorm-drop-residual ]; then
    ! grep -q '^FAIL rmsnorm pure ' "$work/rms-$m-out/device.out" ||
      fail "$m broke a pure RMSNorm case"
  fi
  if [ "$m" = rmsnorm-drop-eps ]; then
    grep -Eq '^FAIL rmsnorm pure bf16->f32 shape=1 3x255 e2 .* nonfinite=[1-9]' "$work/rms-$m-out/device.out" ||
      fail "$m did not produce nonfinite on zero rows"
  fi
  if [ "$m" = rmsnorm-narrow-acc ]; then
    grep -Eq '^FAIL rmsnorm pure f16->f32 shape=3 17x257 e4-overflow different=4369 .* max-error=0\.5 ' "$work/rms-$m-out/device.out" ||
      fail "$m did not collapse F16 256^2 overflow to 0.0 via rms=+Inf"
  fi
  if [ "$m" = rmsnorm-drop-gamma ]; then
    grep -Eq '^FAIL rmsnorm pure bf16->f32 shape=3 17x257 e6 .* last-column=17 ' "$work/rms-$m-out/device.out" ||
      fail "$m missed last-column check on E6"
  fi
  if [ "$m" = rmsnorm-out-roundup ]; then
    python3 - "$work/rms-$m-out/device.out" <<'PYRMSROUNDUP'
import re, sys
text = open(sys.argv[1]).read()
for pat, want in [
    (r'^FAIL rmsnorm pure bf16->f32 shape=1 3x255 e1 .* sentinel=(\d+) ', 3 * (256 - 255)),
    (r'^FAIL rmsnorm pure bf16->f32 shape=3 17x257 e1 .* sentinel=(\d+) ', 17 * (512 - 257)),
]:
    m = re.search(pat, text, re.M)
    if not m or int(m.group(1)) != want:
        raise SystemExit(f'rmsnorm-out-roundup expected sentinel={want}, got {m.group(1) if m else None}')
PYRMSROUNDUP
  fi
  echo "PASS  mutant: $m (legal RMSNorm cubins rejected by ${reds[0]})"
done
rmsnorm_record "$work/rmsnorm"
rc=0
device "$work/rmsnorm.bin" "$gpu_name" "${rmsnorm_args[@]}" > "$work/rmsnorm.out" 2> "$work/rmsnorm.err" || rc=$?
cat "$work/rmsnorm.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/rmsnorm.out")" = pass ] ||
  { cat "$work/rmsnorm.err" >&2; fail "rmsnorm independent reference disagreed"; }
for want in \
  "rmsnorm pure bf16->f32 shape=3 17x257 e4" \
  "rmsnorm pure f16->f32 shape=3 17x257 e4-overflow" \
  "rmsnorm pure f32->f32 shape=2 65x256 sqrt-div" \
  "rmsnorm pure bf16->bf16 shape=0 1x1 e5" \
  "rmsnorm pure f16->f16 shape=0 1x1 e5" \
  "rmsnorm fused bf16->f32 shape=8 4x2 e3" \
  "rmsnorm fused f16->f32 shape=8 4x2 e3" \
  "rmsnorm fused f32->f32 shape=8 4x2 e3" \
  "rmsnorm fused bf16->f32 shape=4 8x3072 e6" \
  "rmsnorm fused f32->f32 shape=6 4x5120 e1"; do
  grep -Eq "^PASS $want different=0 sentinel=0 last-column=0 nonfinite=0 max-error=0\.0 " "$work/rmsnorm.out" ||
    fail "rmsnorm: $want must be bit-exact"
done
echo "PASS  rmsnorm: pure and fused mixed-precision RMSNorm exact and bounded on $gpu_name"

family_verdict=pass
family_summary="rmsnorm:$(sed -n 's/^tiers //p' "$work/rmsnorm.out" | tail -n 1) asm=$asm_probe"
