# GPU layer-2 crossentropy family runner (sourced by scripts/tile-gpu-diff/run.sh).
# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154

# Production Fused Online Cross-Entropy Loss (GPU P0 N9).
# Single-pass chunked log-sum-exp over 64-bit PartitionView with PadNegInf,
# CTA-uniform ignore_index zero-read early exit, single-chunk target logit
# extraction via select, single-pass label smoothing, and Stage 2 reduction.
crossentropy_record() { # output directory; fills ce_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --cross-entropy-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "crossentropy recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "crossentropy recording reported no kernel count"
  ce_args=()
  for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    ce_args+=("$out/$k.cubin" "$k" $(sed -n "s/^plan $k //p" "$out/record.out"))
  done
  [ "${#ce_args[@]}" = "$((7 * count))" ] ||
    fail "crossentropy recording named plans for $((${#ce_args[@]} / 7)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/crossentropy.bin" "$here/crossentropy_diff.dawn"
for m in ce-drop-pad-neginf ce-drop-online-alpha ce-drop-shift-m ce-drop-target-sub \
  ce-bad-tgt-block ce-drop-tgt-col-mask ce-drop-ignore-guard ce-hardcode-ignore-100 \
  ce-lse-wrong-sign ce-smooth-drop-tail-mask ce-reduce-count-ignored; do
  variant="$work/ce-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  crossentropy_record "$work/ce-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rc=0
  device "$work/crossentropy.bin" "$gpu_name" "${ce_args[@]}" > "$work/ce-$m-out/device.out" 2> "$work/ce-$m-out/device.err" || rc=$?
  cat "$work/ce-$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/ce-$m-out/device.out")" = fail ] ||
    { cat "$work/ce-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    ce-drop-pad-neginf)
      reds=("crossentropy ce bf16->f32 ce_bf16_s1 g-neg-tail" "crossentropy ce bf16->f32 ce_bf16_s4 g-neg-tail")
      greens=("crossentropy ce bf16->f32 ce_bf16_s2 g-neg-tail" "crossentropy ce bf16->f32 ce_bf16_s2 general") ;;
    ce-drop-online-alpha)
      reds=("crossentropy ce bf16->f32 ce_bf16_s3 g-rising-peak" "crossentropy ce bf16->f32 ce_bf16_s4 g-rising-peak" "crossentropy ce bf16->f32 ce_bf16_s5 g-rising-peak")
      greens=("crossentropy ce bf16->f32 ce_bf16_s2 g-rising-peak" "crossentropy ce bf16->f32 ce_bf16_s1 general") ;;
    ce-drop-shift-m)
      reds=("crossentropy ce bf16->f32 ce_bf16_s1 g-high-offset" "crossentropy ce bf16->f32 ce_bf16_s3 g-high-offset" "crossentropy ce bf16->f32 ce_bf16_s4 g-high-offset")
      greens=("crossentropy ce bf16->f32 ce_bf16_s0 e3-v1-zero" "crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-neg100") ;;
    ce-drop-target-sub)
      reds=("crossentropy ce bf16->f32 ce_bf16_s1 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s3 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s4 e2-onehot")
      greens=("crossentropy ce bf16->f32 ce_bf16_s0 e3-v1-zero" "crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-neg100") ;;
    ce-bad-tgt-block)
      reds=("crossentropy ce bf16->f32 ce_bf16_s3 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s4 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s5 e2-onehot")
      greens=("crossentropy ce bf16->f32 ce_bf16_s1 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s2 e2-onehot") ;;
    ce-drop-tgt-col-mask)
      reds=("crossentropy ce bf16->f32 ce_bf16_s1 e5-oob-tail" "crossentropy ce bf16->f32 ce_bf16_s3 e5-oob-tail" "crossentropy ce bf16->f32 ce_bf16_s4 e5-oob-tail")
      greens=("crossentropy ce bf16->f32 ce_bf16_s1 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s4 general") ;;
    ce-drop-ignore-guard)
      reds=("crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-neg100" "crossentropy ce bf16->f32 ce_bf16_s4 e1-ignore-neg100" "crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-custom")
      greens=("crossentropy ce bf16->f32 ce_bf16_s1 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s4 e2-onehot") ;;
    ce-hardcode-ignore-100)
      reds=("crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-custom" "crossentropy ce bf16->f32 ce_bf16_s4 e1-ignore-custom" "crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-custom-ign")
      greens=("crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-neg100" "crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-half-ignored") ;;
    ce-lse-wrong-sign)
      reds=("crossentropy ce bf16->f32 ce_bf16_s1 general" "crossentropy ce bf16->f32 ce_bf16_s3 general" "crossentropy ce bf16->f32 ce_bf16_s4 general")
      greens=("crossentropy ce bf16->f32 ce_bf16_s1 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s4 e2-onehot") ;;
    ce-smooth-drop-tail-mask)
      reds=("crossentropy smooth bf16->f32 ce_smooth_bf16_s4 smooth-eps01" "crossentropy smooth bf16->f32 ce_smooth_bf16_s4 smooth-eps10")
      greens=("crossentropy smooth bf16->f32 ce_smooth_bf16_s2 smooth-eps01" "crossentropy ce bf16->f32 ce_bf16_s4 general") ;;
    ce-reduce-count-ignored)
      reds=("crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-half-ignored" "crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-custom-ign" "crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-all-ignored")
      greens=("crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-all-valid" "crossentropy reduce_sum f32->f32 ce_reduce_sum_s2 e4-half-ignored") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/ce-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/ce-$m-out/device.out" || fail "$m broke $want"
  done
  echo "PASS  mutant: $m (legal Cross-Entropy cubins rejected by ${reds[0]})"
done
crossentropy_record "$work/crossentropy"
rc=0
device "$work/crossentropy.bin" "$gpu_name" "${ce_args[@]}" > "$work/crossentropy.out" 2> "$work/crossentropy.err" || rc=$?
cat "$work/crossentropy.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/crossentropy.out")" = pass ] ||
  { cat "$work/crossentropy.err" >&2; fail "crossentropy independent reference disagreed"; }
for want in \
  "crossentropy ce bf16->f32 ce_bf16_s0 e3-v1-zero" \
  "crossentropy ce bf16->f32 ce_bf16_s0 e3-v1-nonzero" \
  "crossentropy ce bf16->f32 ce_bf16_s0 e1-ignore-zero" \
  "crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-neg100" \
  "crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-custom" \
  "crossentropy ce bf16->f32 ce_bf16_s1 e2-onehot" \
  "crossentropy ce bf16->f32 ce_bf16_s1 e5-oob-tail" \
  "crossentropy ce bf16->f32 ce_bf16_s3 e2-onehot" \
  "crossentropy ce bf16->f32 ce_bf16_s4 e2-onehot" \
  "crossentropy ce bf16->f32 ce_bf16_s5 e2-onehot" \
  "crossentropy ce f16->f32 ce_f16_s6 e2-onehot" \
  "crossentropy ce f32->f32 ce_f32_s3 e2-onehot" \
  "crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-all-valid" \
  "crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-half-ignored" \
  "crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-all-ignored" \
  "crossentropy reduce_sum f32->f32 ce_reduce_sum_s2 e4-all-ignored"; do
  grep -Eq "^PASS $want different=0 sentinel=0 nonfinite=0 max-error=0\.0 " "$work/crossentropy.out" ||
    fail "crossentropy: $want must be bit-exact"
done
echo "PASS  crossentropy: fused online Cross-Entropy, label smoothing, and reduction exact and bounded on $gpu_name"

family_verdict=pass
family_summary="crossentropy:$(sed -n 's/^tiers //p' "$work/crossentropy.out" | tail -n 1) asm=$asm_probe"
