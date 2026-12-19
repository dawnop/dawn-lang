# GPU layer-2 swiglu family runner (sourced by scripts/tile-gpu-diff/run.sh).
# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154

# Mixed-precision SwiGLU split and packed [M, 2*D] (GPU P0 N6). The contract
# holds F32 (g / (1.0 + exp(-g))) * u across the full finite domain, dual
# offset tensor_views for odd non-pow2 packed dimensions and single narrow
# output conversion against an independent host oracle. Every plan's geometry
# arrives from the recorder's receipt.
swiglu_record() { # output directory; fills swiglu_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --swiglu-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "swiglu recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "swiglu recording reported no kernel count"
  swiglu_args=()
  for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    swiglu_args+=("$out/$k.cubin" $(sed -n "s/^plan $k //p" "$out/record.out"))
  done
  [ "${#swiglu_args[@]}" = "$((6 * count))" ] ||
    fail "swiglu recording named plans for $((${#swiglu_args[@]} / 6)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/swiglu.bin" "$here/swiglu_diff.dawn"
for m in swiglu-drop-silu swiglu-swap-gate-up swiglu-exp-pos-sign swiglu-drop-one \
  swiglu-drop-up swiglu-packed-pad-offset swiglu-packed-wrong-stride \
  swiglu-narrow-silu swiglu-early-narrow-mul swiglu-narrow-trunc swiglu-out-roundup; do
  variant="$work/swg-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  swiglu_record "$work/swg-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rc=0
  device "$work/swiglu.bin" "$gpu_name" "${swiglu_args[@]}" > "$work/swg-$m-out/device.out" 2> "$work/swg-$m-out/device.err" || rc=$?
  cat "$work/swg-$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/swg-$m-out/device.out")" = fail ] ||
    { cat "$work/swg-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    swiglu-drop-silu)
      reds=("swiglu split bf16->f32 shape=1 3x255 e3" "swiglu packed bf16->f32 shape=1 3x255 e3" "swiglu split bf16->f32 shape=1 3x255 general")
      greens=("swiglu split bf16->f32 shape=1 3x255 e1" "swiglu split bf16->f32 shape=1 3x255 e2") ;;
    swiglu-swap-gate-up)
      reds=("swiglu split bf16->f32 shape=1 3x255 e2" "swiglu split bf16->f32 shape=1 3x255 e3" "swiglu packed bf16->f32 shape=1 3x255 e2")
      greens=("swiglu split bf16->f32 shape=1 3x255 e2-sym" "swiglu packed bf16->f32 shape=1 3x255 e2-sym") ;;
    swiglu-exp-pos-sign)
      reds=("swiglu split bf16->f32 shape=1 3x255 e2" "swiglu split bf16->f32 shape=1 3x255 e3" "swiglu packed bf16->f32 shape=1 3x255 e2")
      greens=("swiglu split bf16->f32 shape=1 3x255 e1" "swiglu packed bf16->f32 shape=1 3x255 e1") ;;
    swiglu-drop-one)
      reds=("swiglu split bf16->f32 shape=1 3x255 e2" "swiglu packed bf16->f32 shape=1 3x255 e2" "swiglu split bf16->f32 shape=1 3x255 general")
      greens=() ;;
    swiglu-drop-up)
      reds=("swiglu split bf16->f32 shape=1 3x255 e2" "swiglu packed bf16->f32 shape=1 3x255 e4")
      greens=("swiglu split bf16->f32 shape=1 3x255 e2-up1" "swiglu packed bf16->f32 shape=1 3x255 e2-up1") ;;
    swiglu-packed-pad-offset)
      reds=("swiglu packed bf16->f32 shape=1 3x255 e4" "swiglu packed bf16->f32 shape=3 17x257 e4" "swiglu packed bf16->f32 shape=4 8x3072 e4" "swiglu packed bf16->f32 shape=5 4x5120 e4" "swiglu packed bf16->f32 shape=6 4x11008 e4")
      greens=("swiglu packed bf16->f32 shape=2 65x256 e4" "swiglu split bf16->f32 shape=1 3x255 e2") ;;
    swiglu-packed-wrong-stride)
      reds=("swiglu packed bf16->f32 shape=1 3x255 e4" "swiglu packed bf16->f32 shape=2 65x256 e4" "swiglu packed bf16->f32 shape=3 17x257 e4")
      greens=("swiglu packed bf16->f32 shape=0 1x1 e4" "swiglu split bf16->f32 shape=1 3x255 e2") ;;
    swiglu-narrow-silu)
      reds=("swiglu split f16->f32 shape=1 3x255 g-f16-ovf" "swiglu packed f16->f32 shape=1 3x255 g-f16-ovf" "swiglu split bf16->f32 shape=1 3x255 general")
      greens=("swiglu split bf16->f32 shape=1 3x255 e1" "swiglu split f16->f32 shape=1 3x255 e1") ;;
    swiglu-early-narrow-mul)
      reds=("swiglu split bf16->f32 shape=1 3x255 e5" "swiglu split f16->f32 shape=1 3x255 e5" "swiglu packed bf16->f32 shape=3 17x257 e5")
      greens=("swiglu split bf16->f32 shape=1 3x255 e1" "swiglu packed bf16->f32 shape=1 3x255 e1") ;;
    swiglu-narrow-trunc)
      reds=("swiglu split bf16->bf16 shape=0 1x1 e6" "swiglu split f16->f16 shape=0 1x1 e6" "swiglu packed bf16->bf16 shape=1 3x255 e6")
      greens=("swiglu split bf16->f32 shape=1 3x255 e5" "swiglu split f32->f32 shape=2 65x256 general") ;;
    swiglu-out-roundup)
      reds=("swiglu split bf16->f32 shape=0 1x1 e1" "swiglu split bf16->f32 shape=1 3x255 e1" "swiglu split bf16->f32 shape=2 65x256 e1" "swiglu split bf16->f32 shape=3 17x257 e1")
      greens=("swiglu split bf16->f32 shape=4 8x3072 e1" "swiglu split bf16->f32 shape=5 4x5120 e1" "swiglu split bf16->f32 shape=6 4x11008 e1") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/swg-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/swg-$m-out/device.out" || fail "$m broke $want"
  done
  if [ "$m" = swiglu-packed-pad-offset ] || [ "$m" = swiglu-packed-wrong-stride ]; then
    ! grep -q '^FAIL swiglu split ' "$work/swg-$m-out/device.out" ||
      fail "$m broke a split SwiGLU case"
  fi
  if [ "$m" = swiglu-narrow-trunc ]; then
    ! grep -q '^FAIL swiglu .* ->f32 ' "$work/swg-$m-out/device.out" ||
      fail "$m broke an F32 output SwiGLU case"
  fi
  if [ "$m" = swiglu-drop-one ]; then
    grep -Eq '^FAIL swiglu split bf16->f32 shape=1 3x255 e2 .* nonfinite=[1-9]' "$work/swg-$m-out/device.out" ||
      fail "$m did not produce nonfinite on +100.0 E2"
  fi
  if [ "$m" = swiglu-out-roundup ]; then
    python3 - "$work/swg-$m-out/device.out" <<'PYSWGROUNDUP'
import re, sys
text = open(sys.argv[1]).read()
for pat, want in [
    (r'^FAIL swiglu split bf16->f32 shape=0 1x1 e1 .* sentinel=(\d+) ', 1 * 32 - 1 * 1),
    (r'^FAIL swiglu split bf16->f32 shape=1 3x255 e1 .* sentinel=(\d+) ', 4 * 256 - 3 * 255),
    (r'^FAIL swiglu split bf16->f32 shape=2 65x256 e1 .* sentinel=(\d+) ', 96 * 256 - 65 * 256),
    (r'^FAIL swiglu split bf16->f32 shape=3 17x257 e1 .* sentinel=(\d+) ', 32 * 384 - 17 * 257),
]:
    m = re.search(pat, text, re.M)
    if not m or int(m.group(1)) != want:
        raise SystemExit(f'swiglu-out-roundup expected sentinel={want}, got {m.group(1) if m else None}')
PYSWGROUNDUP
  fi
  echo "PASS  mutant: $m (legal SwiGLU cubins rejected by ${reds[0]})"
done
swiglu_record "$work/swiglu"
rc=0
device "$work/swiglu.bin" "$gpu_name" "${swiglu_args[@]}" > "$work/swiglu.out" 2> "$work/swiglu.err" || rc=$?
cat "$work/swiglu.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/swiglu.out")" = pass ] ||
  { cat "$work/swiglu.err" >&2; fail "swiglu independent reference disagreed"; }
for want in \
  "swiglu split bf16->f32 shape=1 3x255 e1" \
  "swiglu split bf16->f32 shape=1 3x255 e2" \
  "swiglu split bf16->f32 shape=1 3x255 e3" \
  "swiglu split bf16->f32 shape=1 3x255 e5" \
  "swiglu split f16->f32 shape=1 3x255 e5" \
  "swiglu split f32->f32 shape=2 65x256 e5" \
  "swiglu split bf16->bf16 shape=0 1x1 e6" \
  "swiglu split f16->f16 shape=0 1x1 e6" \
  "swiglu packed bf16->f32 shape=1 3x255 e4" \
  "swiglu packed bf16->f32 shape=3 17x257 e4" \
  "swiglu packed bf16->f32 shape=6 4x11008 e4" \
  "swiglu packed bf16->bf16 shape=1 3x255 e6"; do
  grep -Eq "^PASS $want different=0 sentinel=0 last-column=0 nonfinite=0 max-error=0\.0 " "$work/swiglu.out" ||
    fail "swiglu: $want must be bit-exact"
done
echo "PASS  swiglu: split and packed mixed-precision SwiGLU exact and bounded on $gpu_name"

family_verdict=pass
family_summary="swiglu:$(sed -n 's/^tiers //p' "$work/swiglu.out" | tail -n 1) asm=$asm_probe"
