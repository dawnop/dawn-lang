# GPU layer-2 gqafa family runner (sourced by scripts/tile-gpu-diff/run.sh).
# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154

# Production GQA/MQA FlashAttention (GPU P0 N7). Zero-copy multi-batch
# Grouped(2, hq / hkv) over trace6 (q, k, v, o, scale, kv_len) with natural
# scale, dynamic kv_len prefix, bottom-right causal offset (kv_len - seq_q) and
# causal block-sparse early exit, held against an independent F64 host oracle.
gqafa_record() { # output directory; fills gqafa_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --gqa-fa-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "gqafa recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "gqafa recording reported no kernel count"
  gqafa_args=()
  for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    gqafa_args+=("$out/$k.cubin" "$k" $(sed -n "s/^plan $k //p" "$out/record.out"))
  done
  [ "${#gqafa_args[@]}" = "$((13 * count))" ] ||
    fail "gqafa recording named plans for $((${#gqafa_args[@]} / 13)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/gqafa.bin" "$here/gqa_fa_diff.dawn"
for m in gqa-fa-drop-scale gqa-fa-drop-log2e gqa-fa-drop-prefix-mask gqa-fa-drop-causal-mask \
  gqa-fa-causal-strict-lt gqa-fa-causal-drop-offset gqa-fa-causal-early-stop-short \
  gqa-fa-drop-online-alpha gqa-fa-drop-v-rescale gqa-fa-ignore-kv-len gqa-fa-out-roundup; do
  variant="$work/gqa-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  gqafa_record "$work/gqa-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rc=0
  device "$work/gqafa.bin" "$gpu_name" "${gqafa_args[@]}" > "$work/gqa-$m-out/device.out" 2> "$work/gqa-$m-out/device.err" || rc=$?
  cat "$work/gqa-$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/gqa-$m-out/device.out")" = fail ] ||
    { cat "$work/gqa-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    gqa-fa-drop-scale)
      reds=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 g-scale" "gqafa pure f16->f32 gqafa_pure_f16_f32_s1 g-scale" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s0 general")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s0 e1-p2" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e1-p2") ;;
    gqa-fa-drop-log2e)
      reds=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 g-scale" "gqafa pure f16->f32 gqafa_pure_f16_f32_s1 g-scale" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e5-online")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s0 e1-p2" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e1-p2") ;;
    gqa-fa-drop-prefix-mask)
      reds=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 g-scale" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e3-onehot" "gqafa pure f16->f32 gqafa_pure_f16_f32_s2 g-scale")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s4 e1-p2" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s1 e4-causal") ;;
    gqa-fa-drop-causal-mask)
      reds=("gqafa causal bf16->f32 gqafa_causal_bf16_f32_s0 e4-causal" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s1 e4-causal" "gqafa causal f16->f32 gqafa_causal_f16_f32_s5 e4-causal")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s0 e1-p2" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 general") ;;
    gqa-fa-causal-strict-lt)
      reds=("gqafa causal bf16->f32 gqafa_causal_bf16_f32_s0 e4-causal" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s1 e4-causal" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s3 e4-causal")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s0 e1-p2" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e3-onehot") ;;
    gqa-fa-causal-drop-offset)
      reds=("gqafa causal bf16->f32 gqafa_causal_bf16_f32_s1 e4-causal" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s3 e4-causal" "gqafa causal f16->f32 gqafa_causal_f16_f32_s5 e4-causal")
      greens=("gqafa causal bf16->f32 gqafa_causal_bf16_f32_s0 e4-causal" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s4 e4-causal") ;;
    gqa-fa-causal-early-stop-short)
      reds=("gqafa causal bf16->f32 gqafa_causal_bf16_f32_s4 e4-causal" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s3 e4-causal" "gqafa causal f16->f32 gqafa_causal_f16_f32_s5 e4-causal")
      greens=("gqafa causal bf16->f32 gqafa_causal_bf16_f32_s6 e4-causal" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s4 e1-p2") ;;
    gqa-fa-drop-online-alpha)
      reds=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e5-online" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s4 e5-online" "gqafa pure f16->f32 gqafa_pure_f16_f32_s1 e5-online")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s6 e5-online" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s6 general") ;;
    gqa-fa-drop-v-rescale)
      reds=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e5-online" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s4 e5-online" "gqafa pure f16->f32 gqafa_pure_f16_f32_s1 e5-online")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s6 e5-online" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s6 general") ;;
    gqa-fa-ignore-kv-len)
      reds=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e2-prefix64" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s2 e2-prefix64" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s1 e4-causal-dyn")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s4 e1-p2" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s4 e4-causal") ;;
    gqa-fa-out-roundup)
      reds=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e1-p2" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s3 e1-p2" "gqafa causal f16->f32 gqafa_causal_f16_f32_s5 e4-causal")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s4 e1-p2" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s4 e4-causal") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/gqa-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/gqa-$m-out/device.out" || fail "$m broke $want"
  done
  echo "PASS  mutant: $m (legal GQA FA cubins rejected by ${reds[0]})"
done
gqafa_record "$work/gqafa"
rc=0
device "$work/gqafa.bin" "$gpu_name" "${gqafa_args[@]}" > "$work/gqafa.out" 2> "$work/gqafa.err" || rc=$?
cat "$work/gqafa.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/gqafa.out")" = pass ] ||
  { cat "$work/gqafa.err" >&2; fail "gqafa independent reference disagreed"; }
for want in \
  "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s0 e1-p2" \
  "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e1-p2" \
  "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e2-prefix64" \
  "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s2 e1-p2" \
  "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s3 e1-p2" \
  "gqafa pure f16->f32 gqafa_pure_f16_f32_s1 e3-onehot" \
  "gqafa pure bf16->bf16 gqafa_pure_bf16_bf16_s1 e1-p2" \
  "gqafa pure f16->f16 gqafa_pure_f16_f16_s2 e1-p2" \
  "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s0 e4-causal" \
  "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s1 e4-causal" \
  "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s1 e4-causal-dyn" \
  "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s3 e4-causal" \
  "gqafa causal f16->f32 gqafa_causal_f16_f32_s5 e4-causal" \
  "gqafa causal bf16->bf16 gqafa_causal_bf16_bf16_s1 e4-causal" \
  "gqafa causal f16->f16 gqafa_causal_f16_f16_s5 e4-causal"; do
  grep -Eq "^PASS $want different=0 sentinel=0 nonfinite=0 max-error=0\.0 " "$work/gqafa.out" ||
    fail "gqafa: $want must be bit-exact"
done
echo "PASS  gqafa: pure and causal mixed-precision GQA/MQA FlashAttention exact and bounded on $gpu_name"

family_verdict=pass
family_summary="gqafa:$(sed -n 's/^tiers //p' "$work/gqafa.out" | tail -n 1) asm=$asm_probe"
