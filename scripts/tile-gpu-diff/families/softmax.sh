# GPU layer-2 softmax family runner (sourced by scripts/tile-gpu-diff/run.sh).
# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154

# Mixed-precision row Softmax and causal masked Softmax (GPU P0 N4). The
# contract holds F32 reduction, IEEE exp(rounding<full>) and div(nearest_even),
# PadNegInf tail masking, online (m, l) rescaling and single narrow output
# conversion against an independent host oracle. Every plan's geometry arrives
# from the recorder's receipt.
softmax_record() { # output directory; fills softmax_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --softmax-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "softmax recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "softmax recording reported no kernel count"
  softmax_args=()
  for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    softmax_args+=("$out/$k.cubin" $(sed -n "s/^plan $k //p" "$out/record.out"))
  done
  [ "${#softmax_args[@]}" = "$((6 * count))" ] ||
    fail "softmax recording named plans for $((${#softmax_args[@]} / 6)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/softmax.bin" "$here/softmax_diff.dawn"
softmax_record "$work/softmax-ref"
for m in softmax-no-max-subtract softmax-pad-zero softmax-pad-posinf softmax-no-pad \
  softmax-online-drop-alpha softmax-online-zero-alpha softmax-causal-drop-mask \
  softmax-causal-strict-lt softmax-causal-drop-offset softmax-narrow-acc softmax-out-roundup; do
  variant="$work/smx-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  softmax_record "$work/smx-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  if [ "$m" = softmax-no-pad ]; then
    moved=0
    for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$work/softmax-ref/record.out"); do
      cmp -s "$work/softmax-ref/$k.tilebc" "$work/smx-$m-out/$k.tilebc" || moved=1
    done
    [ "$moved" = 1 ] || fail "$m left every Softmax .tilebc unchanged on $gpu_name: the mutation did not compile"
  fi
  rc=0
  device "$work/softmax.bin" "$gpu_name" "${softmax_args[@]}" > "$work/smx-$m-out/device.out" 2> "$work/smx-$m-out/device.err" || rc=$?
  cat "$work/smx-$m-out/device.out"
  if [ "$m" = softmax-no-pad ]; then
    if [ "$rc" != 0 ] && [ "$(verdict_of "$work/smx-$m-out/device.out")" = fail ]; then
      grep -Eq '^FAIL softmax (pure|causal) .* shape=(0|1|3|7) ' "$work/smx-$m-out/device.out" ||
        { cat "$work/smx-$m-out/device.err" >&2; fail "$m failed without naming a tail shape on $gpu_name"; }
      grep -q '^PASS softmax pure bf16->f32 shape=2 65x256 e1 ' "$work/smx-$m-out/device.out" ||
        fail "$m broke cols=256 control on $gpu_name"
      echo "PASS  mutant: $m (tail shape read poison sentinel on $gpu_name)"
    elif [ "$rc" = 0 ] && [ "$(verdict_of "$work/smx-$m-out/device.out")" = pass ]; then
      echo "SKIP  mutant: $m (.tilebc moved on $gpu_name but boundary-load codegen masked NoPadding; softmax-pad-zero and softmax-pad-posinf hold padding to a hard numeric fail on every card)"
    else
      cat "$work/smx-$m-out/device.err" >&2
      fail "$m produced an unexpected verdict on $gpu_name (rc=$rc)"
    fi
    continue
  fi
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/smx-$m-out/device.out")" = fail ] ||
    { cat "$work/smx-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    softmax-no-max-subtract)
      reds=("softmax pure bf16->f32 shape=2 65x256 e1" "softmax pure bf16->f32 shape=5 4x4096 e1" "softmax pure bf16->f32 shape=2 65x256 e3")
      greens=("softmax pure bf16->f32 shape=2 65x256 e6") ;;
    softmax-pad-zero)
      reds=("softmax pure bf16->f32 shape=1 4x255 e2" "softmax pure bf16->f32 shape=3 17x257 e2" "softmax pure bf16->f32 shape=7 3x1539 e2")
      greens=("softmax pure bf16->f32 shape=2 65x256 e1" "softmax pure bf16->f32 shape=5 4x4096 e1") ;;
    softmax-pad-posinf)
      reds=("softmax pure bf16->f32 shape=1 4x255 e2" "softmax pure bf16->f32 shape=3 17x257 e2" "softmax pure bf16->f32 shape=7 3x1539 e2")
      greens=("softmax pure bf16->f32 shape=2 65x256 e1" "softmax pure bf16->f32 shape=5 4x4096 e1") ;;
    softmax-online-drop-alpha)
      reds=("softmax pure bf16->f32 shape=4 8x3072 g-online" "softmax pure bf16->f32 shape=5 4x4096 g-online" "softmax pure bf16->f32 shape=6 4x5120 g-online")
      greens=("softmax pure bf16->f32 shape=1 4x255 e2" "softmax pure bf16->f32 shape=2 65x256 general" "softmax pure bf16->f32 shape=3 17x257 e2") ;;
    softmax-online-zero-alpha)
      reds=("softmax pure bf16->f32 shape=4 8x3072 e4" "softmax pure bf16->f32 shape=5 4x4096 e4" "softmax pure bf16->f32 shape=4 8x3072 g-online")
      greens=("softmax pure bf16->f32 shape=1 4x255 e2" "softmax pure bf16->f32 shape=2 65x256 general" "softmax pure bf16->f32 shape=3 17x257 e2") ;;
    softmax-causal-drop-mask)
      reds=("softmax causal bf16->f32 shape=1 4x255 e5-off0" "softmax causal bf16->f32 shape=2 65x256 e5-off0" "softmax causal bf16->f32 shape=4 8x3072 e5-prefill")
      greens=("softmax pure bf16->f32 shape=2 65x256 e1" "softmax pure bf16->f32 shape=4 8x3072 g-online") ;;
    softmax-causal-strict-lt)
      reds=("softmax causal bf16->f32 shape=0 1x1 e1" "softmax causal bf16->f32 shape=1 4x255 e5-off0" "softmax causal bf16->f32 shape=2 65x256 e1")
      greens=("softmax pure bf16->f32 shape=2 65x256 e1" "softmax pure bf16->f32 shape=4 8x3072 g-online") ;;
    softmax-causal-drop-offset)
      reds=("softmax causal bf16->f32 shape=1 4x255 e5-prefill" "softmax causal bf16->f32 shape=4 8x3072 e5-prefill")
      greens=("softmax causal bf16->f32 shape=1 4x255 e5-off0" "softmax causal bf16->f32 shape=2 65x256 e5-off0" "softmax causal bf16->f32 shape=4 8x3072 e5-off0") ;;
    softmax-narrow-acc)
      reds=("softmax pure bf16->f32 shape=3 17x257 g-acc-bf16" "softmax pure f16->f32 shape=5 4x4096 g-acc-f16" "softmax pure f16->f32 shape=1 4x255 general")
      greens=("softmax pure bf16->f32 shape=0 1x1 e1" "softmax pure bf16->bf16 shape=0 1x1 e1" "softmax pure f16->f16 shape=0 1x1 e1" "softmax pure f32->f32 shape=2 65x256 g-acc-f32") ;;
    softmax-out-roundup)
      reds=("softmax pure bf16->f32 shape=1 4x255 e2" "softmax pure bf16->f32 shape=3 17x257 e2" "softmax pure bf16->f32 shape=7 3x1539 e2")
      greens=("softmax pure bf16->f32 shape=2 65x256 e1" "softmax pure bf16->f32 shape=5 4x4096 e1") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/smx-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/smx-$m-out/device.out" || fail "$m broke $want"
  done
  if [ "$m" = softmax-causal-drop-mask ] || [ "$m" = softmax-causal-strict-lt ] || [ "$m" = softmax-causal-drop-offset ]; then
    ! grep -q '^FAIL softmax pure ' "$work/smx-$m-out/device.out" ||
      fail "$m broke a pure Softmax case"
  fi
  if [ "$m" = softmax-no-max-subtract ]; then
    grep -Eq '^FAIL softmax pure bf16->f32 shape=2 65x256 e1 .* nonfinite=[1-9]' "$work/smx-$m-out/device.out" ||
      fail "$m did not produce nonfinite on +100.0 E1"
  fi
  if [ "$m" = softmax-pad-posinf ]; then
    grep -Eq '^FAIL softmax pure bf16->f32 shape=1 4x255 e2 .* nonfinite=[1-9]' "$work/smx-$m-out/device.out" ||
      fail "$m did not produce nonfinite on PadPosInf tail"
    grep -Eq '^FAIL softmax pure bf16->f32 shape=7 3x1539 e2 .* nonfinite=[1-9]' "$work/smx-$m-out/device.out" ||
      fail "$m did not produce nonfinite on 2-pass PadPosInf tail"
  fi
  if [ "$m" = softmax-causal-strict-lt ]; then
    grep -Eq '^FAIL softmax causal bf16->f32 shape=1 4x255 e5-off0 .* nonfinite=[1-9]' "$work/smx-$m-out/device.out" ||
      fail "$m did not produce nonfinite on all-masked row 0"
  fi
  if [ "$m" = softmax-out-roundup ]; then
    python3 - "$work/smx-$m-out/device.out" <<'PYSMXROUNDUP'
import re, sys
text = open(sys.argv[1]).read()
for pat, want in [
    (r'^FAIL softmax pure bf16->f32 shape=1 4x255 e2 .* sentinel=(\d+) ', 4 * (256 - 255)),
    (r'^FAIL softmax pure bf16->f32 shape=3 17x257 e2 .* sentinel=(\d+) ', 17 * (512 - 257)),
    (r'^FAIL softmax pure bf16->f32 shape=7 3x1539 e2 .* sentinel=(\d+) ', 3 * (2048 - 1539)),
]:
    m = re.search(pat, text, re.M)
    if not m or int(m.group(1)) != want:
        raise SystemExit(f'softmax-out-roundup expected sentinel={want}, got {m.group(1) if m else None}')
PYSMXROUNDUP
  fi
  echo "PASS  mutant: $m (legal Softmax cubins rejected by ${reds[0]})"
done
softmax_record "$work/softmax"
rc=0
device "$work/softmax.bin" "$gpu_name" "${softmax_args[@]}" > "$work/softmax.out" 2> "$work/softmax.err" || rc=$?
cat "$work/softmax.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/softmax.out")" = pass ] ||
  { cat "$work/softmax.err" >&2; fail "softmax independent reference disagreed"; }
for want in \
  "softmax pure bf16->f32 shape=0 1x1 e1" \
  "softmax pure bf16->f32 shape=1 4x255 e2" \
  "softmax pure bf16->f32 shape=2 65x256 e6" \
  "softmax pure bf16->f32 shape=3 17x257 g-acc-bf16" \
  "softmax pure bf16->f32 shape=4 8x3072 e4" \
  "softmax pure bf16->f32 shape=5 4x4096 e1" \
  "softmax pure bf16->f32 shape=7 3x1539 e2" \
  "softmax pure f16->f32 shape=5 4x4096 e4" \
  "softmax pure f16->f32 shape=5 4x4096 g-acc-f16" \
  "softmax pure f32->f32 shape=6 4x5120 e4" \
  "softmax causal bf16->f32 shape=1 4x255 e5-off0" \
  "softmax causal bf16->f32 shape=4 8x3072 e5-prefill" \
  "softmax causal f16->f32 shape=5 4x4096 e5-prefill" \
  "softmax causal f32->f32 shape=4 8x3072 e5-prefill"; do
  grep -Eq "^PASS $want different=0 sentinel=0 last-column=0 nonfinite=0 max-error=0\.0 " "$work/softmax.out" ||
    fail "softmax: $want must be bit-exact"
done
echo "PASS  softmax: pure and causal mixed-precision Softmax exact and bounded on $gpu_name"

family_verdict=pass
family_summary="softmax:$(sed -n 's/^tiers //p' "$work/softmax.out" | tail -n 1) asm=$asm_probe"
