# GPU layer-2 splitkv family runner (sourced by scripts/tile-gpu-diff/run.sh).
# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154

# Production FlashDecoding / Split-KV GQA Decode Attention (GPU P0 N8).
# Two-stage split_kv_part (GQA group-packed Tensor Core MMA with dynamic kv_len
# and empty-split guard) + split_kv_combine (two-pass O(1)-register LSE
# reduction) launched back-to-back over shared O_part/LSE_part device buffers,
# held against an independent F64 host oracle and S=1 vs S=4 invariance.
splitkv_record() { # output directory; fills splitkv_args
  local out="$1" count id p_name c_name rest
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --split-kv-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "splitkv recording failed"; }
  count="$(sed -n 's/^pairs //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "splitkv recording reported no pair count"
  splitkv_args=()
  while read -r _tag id p_name c_name rest; do
    assemble_golden "$p_name" "$out/$p_name.tilebc" "$out/$p_name.cubin"
    assemble_golden "$c_name" "$out/$c_name.tilebc" "$out/$c_name.cubin"
    # shellcheck disable=SC2206
    splitkv_args+=("$out/$p_name.cubin" "$p_name" "$out/$c_name.cubin" "$c_name" "$id" $rest)
  done < <(grep '^pair ' "$out/record.out")
  [ "${#splitkv_args[@]}" = "$((15 * count))" ] ||
    fail "splitkv recording named plans for $((${#splitkv_args[@]} / 15)) of the $count pairs it recorded"
}
build_native "$root/std" "$work/splitkv.bin" "$here/splitkv_diff.dawn"
for m in splitkv-bad-kv-start splitkv-short-kv-end splitkv-drop-scale splitkv-drop-log2e \
  splitkv-drop-tail-mask splitkv-ignore-kv-len splitkv-drop-empty-guard \
  splitkv-part-drop-online-alpha splitkv-part-wrong-lse \
  splitkv-combine-drop-lse-max splitkv-combine-unweighted-avg; do
  variant="$work/splitkv-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  splitkv_record "$work/splitkv-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rc=0
  device "$work/splitkv.bin" "$gpu_name" "${splitkv_args[@]}" > "$work/splitkv-$m-out/device.out" 2> "$work/splitkv-$m-out/device.err" || rc=$?
  cat "$work/splitkv-$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/splitkv-$m-out/device.out")" = fail ] ||
    { cat "$work/splitkv-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    splitkv-bad-kv-start)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s1 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s2 e1-p2")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s3 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s4 e1-p2") ;;
    splitkv-short-kv-end)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s1 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s4 e1-p2")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e2-empty" "splitkv bf16->f32 splitkv_bf16_f32_s4 e2-empty") ;;
    splitkv-drop-scale)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e4-scale" "splitkv bf16->f32 splitkv_bf16_f32_s1 e4-scale" "splitkv bf16->f32 splitkv_bf16_f32_s0 general")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s1 e1-p2") ;;
    splitkv-drop-log2e)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e4-scale" "splitkv bf16->f32 splitkv_bf16_f32_s1 e4-scale" "splitkv bf16->f32 splitkv_bf16_f32_s4 e3b-split-weight")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s1 e1-p2") ;;
    splitkv-drop-tail-mask)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s1 e3c-unequal-lse" "splitkv bf16->f32 splitkv_bf16_f32_s2 e3c-unequal-lse" "splitkv bf16->f32 splitkv_bf16_f32_s3 e3c-unequal-lse" "splitkv bf16->f32 splitkv_bf16_f32_s5 e3c-unequal-lse")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s4 e1-p2") ;;
    splitkv-ignore-kv-len)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e2-empty" "splitkv bf16->f32 splitkv_bf16_f32_s1 e2-empty" "splitkv bf16->f32 splitkv_bf16_f32_s2 e2-empty")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s4 e1-p2") ;;
    splitkv-drop-empty-guard)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e2-empty" "splitkv bf16->f32 splitkv_bf16_f32_s1 e2-empty" "splitkv bf16->f32 splitkv_bf16_f32_s2 e2-empty")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s3 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s4 e2-empty") ;;
    splitkv-part-drop-online-alpha)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s3 e3b-split-weight" "splitkv bf16->f32 splitkv_bf16_f32_s4 e3b-split-weight")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e3b-split-weight" "splitkv bf16->f32 splitkv_bf16_f32_s5 e3b-split-weight") ;;
    splitkv-part-wrong-lse)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s5 e3c-unequal-lse" "splitkv bf16->f32 splitkv_bf16_f32_s1 e3c-unequal-lse" "splitkv bf16->f32 splitkv_bf16_f32_s2 e3c-unequal-lse")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s3 e3c-unequal-lse") ;;
    splitkv-combine-drop-lse-max)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e3a-high-offset" "splitkv bf16->f32 splitkv_bf16_f32_s1 e3a-high-offset" "splitkv bf16->f32 splitkv_bf16_f32_s4 e3a-high-offset")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s4 e1-p2") ;;
    splitkv-combine-unweighted-avg)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e3b-split-weight" "splitkv bf16->f32 splitkv_bf16_f32_s1 e3b-split-weight" "splitkv bf16->f32 splitkv_bf16_f32_s5 e3b-split-weight")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s4 e3b-split-weight") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/splitkv-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/splitkv-$m-out/device.out" || fail "$m broke $want"
  done
  echo "PASS  mutant: $m (legal Split-KV cubins rejected by ${reds[0]})"
done
splitkv_record "$work/splitkv"
rc=0
device "$work/splitkv.bin" "$gpu_name" "${splitkv_args[@]}" > "$work/splitkv.out" 2> "$work/splitkv.err" || rc=$?
cat "$work/splitkv.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/splitkv.out")" = pass ] ||
  { cat "$work/splitkv.err" >&2; fail "splitkv independent reference disagreed"; }
for want in \
  "splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" \
  "splitkv bf16->f32 splitkv_bf16_f32_s0 e2-empty" \
  "splitkv bf16->f32 splitkv_bf16_f32_s0 e3a-high-offset" \
  "splitkv bf16->bf16 splitkv_bf16_bf16_s0 e1-p2" \
  "splitkv bf16->f32 splitkv_bf16_f32_s1 e1-p2" \
  "splitkv bf16->f32 splitkv_bf16_f32_s1 e2-empty" \
  "splitkv bf16->bf16 splitkv_bf16_bf16_s1 e1-p2" \
  "splitkv f16->f32 splitkv_f16_f32_s1 e1-p2" \
  "splitkv bf16->f32 splitkv_bf16_f32_s2 e2-empty" \
  "splitkv f16->f16 splitkv_f16_f16_s2 e1-p2" \
  "splitkv bf16->f32 splitkv_bf16_f32_s3 e1-p2" \
  "splitkv bf16->f32 splitkv_bf16_f32_s4 e1-p2" \
  "splitkv bf16->f32 splitkv_bf16_f32_s5 e1-p2"; do
  grep -Eq "^PASS $want different=0 sentinel=0 nonfinite=0 max-error=0\.0 " "$work/splitkv.out" ||
    fail "splitkv: $want must be bit-exact"
done
grep -q "^PASS splitkv bf16->f32 splitkv_invariance s0-vs-s4 different=0 sentinel=0 nonfinite=0 " "$work/splitkv.out" ||
  fail "splitkv: S=1 vs S=4 invariance check did not pass"
echo "PASS  splitkv: two-stage mixed-precision Split-KV GQA decode exact, split-invariant, and bounded on $gpu_name"

family_verdict=pass
family_summary="splitkv:$(sed -n 's/^tiers //p' "$work/splitkv.out" | tail -n 1) asm=$asm_probe"
