# GPU layer-2 layernorm family runner (sourced by scripts/tile-gpu-diff/run.sh).
# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154

# Production LayerNorm and Fused Residual+LayerNorm (GPU P0 N10).
# Uses standalone L0-b scripts/tile-golden/families/layernorm/kernels.dawn via
# prepare_family_proj / mutate_family_proj.
layernorm_record() { # output directory; fills ln_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$fam_proj" -- --layernorm-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "layernorm recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "layernorm recording reported no kernel count"
  ln_args=()
  for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    # shellcheck disable=SC2206
    ln_args+=("$out/$k.cubin" "$k" $(sed -n "s/^plan $k //p" "$out/record.out"))
  done
  [ "${#ln_args[@]}" = "$((9 * count))" ] ||
    fail "layernorm recording named plans for $((${#ln_args[@]} / 9)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/layernorm.bin" "$here/layernorm_diff.dawn"
for m in ln-drop-mean ln-naive-ex2-var ln-drop-var-tail-mask ln-drop-welford-cross-term \
  ln-div-padded-d ln-drop-eps ln-drop-gamma ln-drop-beta ln-drop-residual \
  ln-use-rsqrt ln-out-roundup; do
  mutate_family_proj layernorm "$m" "$work/ln-$m-tree"
  layernorm_record "$work/ln-$m-out"
  rc=0
  device "$work/layernorm.bin" "$gpu_name" "${ln_args[@]}" > "$work/ln-$m-out/device.out" 2> "$work/ln-$m-out/device.err" || rc=$?
  cat "$work/ln-$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/ln-$m-out/device.out")" = fail ] ||
    { cat "$work/ln-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    ln-drop-mean)
      reds=("layernorm ln bf16->f32 ln_bf16_f32_s4 e2-const-nonzero" "layernorm ln f32->f32 ln_f32_f32_s8 e3-large-shift")
      greens=("layernorm ln bf16->f32 ln_bf16_f32_s2 e1-sym" "layernorm ln bf16->f32 ln_bf16_f32_s8 e1-sym") ;;
    ln-naive-ex2-var)
      reds=("layernorm ln f32->f32 ln_f32_f32_s2 e3-large-shift" "layernorm ln f32->f32 ln_f32_f32_s8 e3-large-shift" "layernorm res f32->f32 ln_res_f32_f32_s8 e3-large-shift")
      greens=("layernorm ln bf16->f32 ln_bf16_f32_s2 e1-sym" "layernorm ln bf16->f32 ln_bf16_f32_s4 e2-const-nonzero") ;;
    ln-drop-var-tail-mask)
      reds=("layernorm ln bf16->f32 ln_bf16_f32_s4 e2-tail-shifted" "layernorm ln bf16->f32 ln_bf16_f32_s3 e2-tail-shifted" "layernorm ln bf16->f32 ln_bf16_f32_s6 e2-tail-shifted")
      greens=("layernorm ln bf16->f32 ln_bf16_f32_s2 e2-tail-shifted" "layernorm ln bf16->f32 ln_bf16_f32_s8 e1-sym") ;;
    ln-drop-welford-cross-term)
      reds=("layernorm ln bf16->f32 ln_bf16_f32_s8 e4-welford-cross" "layernorm ln f32->f32 ln_f32_f32_s8 e4-welford-cross" "layernorm ln bf16->f32 ln_bf16_f32_s7 e4-welford-cross")
      greens=("layernorm ln bf16->f32 ln_bf16_f32_s4 e2-tail-shifted" "layernorm ln bf16->f32 ln_bf16_f32_s2 e1-sym") ;;
    ln-div-padded-d)
      reds=("layernorm ln bf16->f32 ln_bf16_f32_s4 e1-sym" "layernorm ln bf16->f32 ln_bf16_f32_s7 e1-sym" "layernorm ln bf16->f32 ln_bf16_f32_s9 e1-sym")
      greens=("layernorm ln bf16->f32 ln_bf16_f32_s2 e1-sym" "layernorm ln bf16->f32 ln_bf16_f32_s8 e1-sym") ;;
    ln-drop-eps)
      reds=("layernorm ln bf16->f32 ln_bf16_f32_s2 e1-sym" "layernorm ln bf16->f32 ln_bf16_f32_s4 e2-const-nonzero")
      greens=("layernorm ln bf16->f32 ln_bf16_f32_s2 e1-zero-eps" "layernorm ln f32->f32 ln_f32_f32_s2 e1-zero-eps") ;;
    ln-drop-gamma)
      reds=("layernorm ln bf16->f32 ln_bf16_f32_s4 e6-gamma" "layernorm ln bf16->f32 ln_bf16_f32_s8 e6-gamma")
      greens=("layernorm ln bf16->f32 ln_bf16_f32_s2 e1-sym" "layernorm ln bf16->f32 ln_bf16_f32_s8 e1-sym") ;;
    ln-drop-beta)
      reds=("layernorm ln bf16->f32 ln_bf16_f32_s2 e1-sym" "layernorm ln bf16->f32 ln_bf16_f32_s4 e2-const-nonzero")
      greens=("layernorm nobias bf16->bf16 ln_nobias_bf16_bf16_s5 e1-sym" "layernorm nobias bf16->f32 ln_nobias_bf16_f32_s4 e1-sym") ;;
    ln-drop-residual)
      reds=("layernorm res bf16->f32 ln_res_bf16_f32_s4 e1-sym" "layernorm res bf16->f32 ln_res_bf16_f32_s1 e5-res-cancel" "layernorm res bf16->f32 ln_res_bf16_f32_s4 e5-res-cancel")
      greens=("layernorm ln bf16->f32 ln_bf16_f32_s4 e1-sym" "layernorm nobias bf16->f32 ln_nobias_bf16_f32_s4 e1-sym") ;;
    ln-use-rsqrt)
      reds=("layernorm ln f32->f32 ln_f32_f32_s2 sqrt-div")
      greens=("layernorm ln f32->f32 ln_f32_f32_s2 e1-sym") ;;
    ln-out-roundup)
      reds=("layernorm ln bf16->f32 ln_bf16_f32_s1 e2-const-nonzero" "layernorm ln bf16->f32 ln_bf16_f32_s4 e1-sym" "layernorm ln bf16->f32 ln_bf16_f32_s7 e1-sym")
      greens=("layernorm ln bf16->f32 ln_bf16_f32_s2 e1-sym" "layernorm ln bf16->f32 ln_bf16_f32_s8 e1-sym") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/ln-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/ln-$m-out/device.out" || fail "$m broke $want"
  done
  echo "PASS  mutant: $m (legal LayerNorm cubins rejected by ${reds[0]})"
done
prepare_family_proj layernorm
layernorm_record "$work/layernorm"
rc=0
device "$work/layernorm.bin" "$gpu_name" "${ln_args[@]}" > "$work/layernorm.out" 2> "$work/layernorm.err" || rc=$?
cat "$work/layernorm.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/layernorm.out")" = pass ] ||
  { cat "$work/layernorm.err" >&2; fail "layernorm independent reference disagreed"; }
for want in \
  "layernorm ln bf16->f32 ln_bf16_f32_s0 e2-const-nonzero" \
  "layernorm ln bf16->f32 ln_bf16_f32_s2 e1-sym" \
  "layernorm ln bf16->f32 ln_bf16_f32_s2 e1-zero-eps" \
  "layernorm ln bf16->f32 ln_bf16_f32_s2 e2-tail-shifted" \
  "layernorm ln bf16->f32 ln_bf16_f32_s4 e1-sym" \
  "layernorm ln bf16->f32 ln_bf16_f32_s4 e2-const-nonzero" \
  "layernorm ln bf16->f32 ln_bf16_f32_s4 e2-tail-shifted" \
  "layernorm ln bf16->f32 ln_bf16_f32_s4 e6-gamma" \
  "layernorm ln bf16->f32 ln_bf16_f32_s7 e2-tail-shifted" \
  "layernorm ln bf16->f32 ln_bf16_f32_s8 e3-bf16-shift" \
  "layernorm ln bf16->f32 ln_bf16_f32_s8 e4-welford-cross" \
  "layernorm ln bf16->f32 ln_bf16_f32_s9 e2-tail-shifted" \
  "layernorm ln f32->f32 ln_f32_f32_s2 e3-large-shift" \
  "layernorm ln f32->f32 ln_f32_f32_s2 sqrt-div" \
  "layernorm ln f32->f32 ln_f32_f32_s8 e3-large-shift" \
  "layernorm ln f32->f32 ln_f32_f32_s8 e4-welford-cross" \
  "layernorm nobias bf16->bf16 ln_nobias_bf16_bf16_s5 e1-sym" \
  "layernorm res bf16->f32 ln_res_bf16_f32_s4 e5-res-cancel" \
  "layernorm res f16->f16 ln_res_f16_f16_s7 e5-f16-overflow" \
  "layernorm res f32->f32 ln_res_f32_f32_s8 e3-large-shift" \
  "layernorm res f32->f32 ln_res_f32_f32_s8 e4-welford-cross"; do
  grep -Eq "^PASS $want different=0 sentinel=0 .* nonfinite=0 max-error=0\.0 " "$work/layernorm.out" ||
    fail "layernorm: $want must be bit-exact"
done
echo "PASS  layernorm: single-block centered and multi-block Chan-Welford LayerNorm + Residual exact and bounded on $gpu_name"

family_verdict=pass
family_summary="layernorm:$(sed -n 's/^tiers //p' "$work/layernorm.out" | tail -n 1) asm=$asm_probe"
