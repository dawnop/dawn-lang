# GPU layer-2 rope family runner (sourced by scripts/tile-gpu-diff/run.sh).
# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154

# Mixed-precision RoPE Half-Split and Interleaved (GPU P0 N5). The contract
# holds F32 rotation over 3D [bh, seq, head_dim] tensors, strided_view cos/sin
# loading at arbitrary pos_offset, Half-Split vs Interleaved separation and
# single narrow output conversion against an independent host oracle. Every
# plan's geometry arrives from the recorder's receipt.
rope_record() { # output directory; fills rope_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --rope-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "rope recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "rope recording reported no kernel count"
  rope_args=()
  for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    rope_args+=("$out/$k.cubin" $(sed -n "s/^plan $k //p" "$out/record.out"))
  done
  [ "${#rope_args[@]}" = "$((7 * count))" ] ||
    fail "rope recording named plans for $((${#rope_args[@]} / 7)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/rope.bin" "$here/rope_diff.dawn"
for m in rope-sign-flip-y0 rope-sign-flip-y1 rope-swap-cos-sin rope-drop-pos-offset \
  rope-offset-as-tile rope-half-as-interleaved rope-interleaved-as-half \
  rope-narrow-rotate rope-out-roundup rope-trig-narrow-bf16 rope-drop-y1-store; do
  variant="$work/rope-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rope_record "$work/rope-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rc=0
  device "$work/rope.bin" "$gpu_name" "${rope_args[@]}" > "$work/rope-$m-out/device.out" 2> "$work/rope-$m-out/device.err" || rc=$?
  cat "$work/rope-$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/rope-$m-out/device.out")" = fail ] ||
    { cat "$work/rope-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    rope-sign-flip-y0)
      reds=("rope half bf16->f32 shape=0 8x1x64 e2" "rope half bf16->f32 shape=0 8x1x64 e4" "rope interleaved bf16->f32 shape=1 32x17x128 e2")
      greens=("rope half bf16->f32 shape=0 8x1x64 e1" "rope half bf16->f32 shape=0 8x1x64 e3" "rope interleaved bf16->f32 shape=1 32x17x128 e1") ;;
    rope-sign-flip-y1)
      reds=("rope half bf16->f32 shape=0 8x1x64 e2" "rope half bf16->f32 shape=0 8x1x64 e4" "rope interleaved bf16->f32 shape=1 32x17x128 e2")
      greens=("rope half bf16->f32 shape=0 8x1x64 e1" "rope half bf16->f32 shape=0 8x1x64 e3" "rope interleaved bf16->f32 shape=1 32x17x128 e1") ;;
    rope-swap-cos-sin)
      reds=("rope half bf16->f32 shape=0 8x1x64 e1" "rope half bf16->f32 shape=0 8x1x64 e2" "rope interleaved bf16->f32 shape=1 32x17x128 e3")
      greens=() ;;
    rope-drop-pos-offset)
      reds=("rope half bf16->f32 shape=0 8x1x64 e5-off13" "rope half bf16->f32 shape=1 32x17x128 e5-off37" "rope interleaved bf16->f32 shape=2 4x255x128 e5-off257")
      greens=("rope half bf16->f32 shape=0 8x1x64 e5-off0" "rope half bf16->f32 shape=1 32x17x128 e5-off0" "rope interleaved bf16->f32 shape=2 4x255x128 e5-off0") ;;
    rope-offset-as-tile)
      reds=("rope half bf16->f32 shape=0 8x1x64 e5-off13" "rope half bf16->f32 shape=1 32x17x128 e5-off37" "rope interleaved bf16->f32 shape=0 8x1x64 e5-off13")
      greens=("rope half bf16->f32 shape=0 8x1x64 e5-off0" "rope half bf16->f32 shape=1 32x17x128 e5-off0" "rope half bf16->f32 shape=4 8x64x256 general-off192") ;;
    rope-half-as-interleaved)
      reds=("rope half bf16->f32 shape=0 8x1x64 e4" "rope half bf16->f32 shape=1 32x17x128 e4" "rope half bf16->f32 shape=0 8x1x64 e2")
      greens=("rope interleaved bf16->f32 shape=0 8x1x64 e4" "rope interleaved bf16->f32 shape=1 32x17x128 e4") ;;
    rope-interleaved-as-half)
      reds=("rope interleaved bf16->f32 shape=0 8x1x64 e4" "rope interleaved bf16->f32 shape=1 32x17x128 e4" "rope interleaved bf16->f32 shape=0 8x1x64 e2")
      greens=("rope half bf16->f32 shape=0 8x1x64 e4" "rope half bf16->f32 shape=1 32x17x128 e4") ;;
    rope-narrow-rotate)
      reds=("rope half bf16->f32 shape=0 8x1x64 e6-prec" "rope half f16->f32 shape=0 8x1x64 e6-prec" "rope interleaved bf16->f32 shape=1 32x17x128 general-off0")
      greens=("rope half bf16->f32 shape=0 8x1x64 e1" "rope interleaved bf16->f32 shape=1 32x17x128 e1") ;;
    rope-out-roundup)
      reds=("rope half bf16->f32 shape=0 8x1x64 e1" "rope half bf16->f32 shape=1 32x17x128 e1" "rope half bf16->f32 shape=2 4x255x128 e1" "rope half bf16->f32 shape=3 4x257x64 e1" "rope half bf16->f32 shape=6 1x3x64 e1")
      greens=("rope half bf16->f32 shape=4 8x64x256 e1" "rope half bf16->f32 shape=5 2x1024x128 e1") ;;
    rope-trig-narrow-bf16)
      reds=("rope half bf16->f32 shape=0 8x1x64 e6-trig" "rope interleaved bf16->f32 shape=0 8x1x64 e6-trig" "rope half bf16->f32 shape=1 32x17x128 general-off0")
      greens=("rope half bf16->f32 shape=0 8x1x64 e1" "rope half bf16->f32 shape=0 8x1x64 e2") ;;
    rope-drop-y1-store)
      reds=("rope half bf16->f32 shape=0 8x1x64 e1" "rope interleaved bf16->f32 shape=0 8x1x64 e1" "rope half bf16->f32 shape=1 32x17x128 e4")
      greens=() ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/rope-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/rope-$m-out/device.out" || fail "$m broke $want"
  done
  if [ "$m" = rope-half-as-interleaved ]; then
    ! grep -q '^FAIL rope interleaved ' "$work/rope-$m-out/device.out" ||
      fail "$m broke an Interleaved RoPE case"
  fi
  if [ "$m" = rope-interleaved-as-half ]; then
    ! grep -q '^FAIL rope half ' "$work/rope-$m-out/device.out" ||
      fail "$m broke a Half-Split RoPE case"
  fi
  if [ "$m" = rope-out-roundup ]; then
    python3 - "$work/rope-$m-out/device.out" <<'PYROPEROUNDUP'
import re, sys
text = open(sys.argv[1]).read()
for pat, want in [
    (r'^FAIL rope half bf16->f32 shape=0 8x1x64 e1 .* sentinel=(\d+) ', 8 * (16 - 1) * 64),
    (r'^FAIL rope half bf16->f32 shape=1 32x17x128 e1 .* sentinel=(\d+) ', 32 * (32 - 17) * 128),
    (r'^FAIL rope half bf16->f32 shape=2 4x255x128 e1 .* sentinel=(\d+) ', 4 * (256 - 255) * 128),
    (r'^FAIL rope half bf16->f32 shape=3 4x257x64 e1 .* sentinel=(\d+) ', 4 * (320 - 257) * 64),
    (r'^FAIL rope half bf16->f32 shape=6 1x3x64 e1 .* sentinel=(\d+) ', 1 * (16 - 3) * 64),
]:
    m = re.search(pat, text, re.M)
    if not m or int(m.group(1)) != want:
        raise SystemExit(f'rope-out-roundup expected sentinel={want}, got {m.group(1) if m else None}')
PYROPEROUNDUP
  fi
  echo "PASS  mutant: $m (legal RoPE cubins rejected by ${reds[0]})"
done
rope_record "$work/rope"
rc=0
device "$work/rope.bin" "$gpu_name" "${rope_args[@]}" > "$work/rope.out" 2> "$work/rope.err" || rc=$?
cat "$work/rope.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/rope.out")" = pass ] ||
  { cat "$work/rope.err" >&2; fail "rope independent reference disagreed"; }
for want in \
  "rope half bf16->f32 shape=0 8x1x64 e1" \
  "rope half bf16->f32 shape=0 8x1x64 e4" \
  "rope half bf16->f32 shape=0 8x1x64 e5-off13" \
  "rope half bf16->f32 shape=0 8x1x64 e6-prec" \
  "rope half bf16->f32 shape=0 8x1x64 e6-trig" \
  "rope half bf16->bf16 shape=0 8x1x64 e6-midpoint" \
  "rope half f16->f16 shape=0 8x1x64 e6-midpoint" \
  "rope interleaved bf16->f32 shape=1 32x17x128 e4" \
  "rope interleaved bf16->f32 shape=2 4x255x128 e5-off257" \
  "rope interleaved f16->f32 shape=0 8x1x64 e6-prec" \
  "rope interleaved bf16->bf16 shape=0 8x1x64 e6-midpoint" \
  "rope interleaved f16->f16 shape=0 8x1x64 e6-midpoint"; do
  grep -Eq "^PASS $want different=0 sentinel=0 last-column=0 nonfinite=0 max-error=0\.0 " "$work/rope.out" ||
    fail "rope: $want must be bit-exact"
done
echo "PASS  rope: Half-Split and Interleaved mixed-precision RoPE exact and bounded on $gpu_name"

family_verdict=pass
family_summary="rope:$(sed -n 's/^tiers //p' "$work/rope.out" | tail -n 1) asm=$asm_probe"
