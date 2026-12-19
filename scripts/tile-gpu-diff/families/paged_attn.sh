# GPU layer-2 paged_attn family runner (sourced by scripts/tile-gpu-diff/run.sh).
# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154

# Production PagedAttention / Block-Table Indexed Split-KV GQA Decode (GPU P0 N11).
# Uses standalone L0-b scripts/tile-golden/families/paged_attn/kernels.dawn via
# prepare_family_proj / mutate_family_proj.
paged_attn_record() { # output directory; fills pa_args
  local out="$1" count id part_name comb_name b hq hkv np mb ps d sp bm bk in_dt out_dt
  mkdir -p "$out"
  "$root/bin/dawn" run "$fam_proj" -- --paged-attn-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "paged_attn recording failed"; }
  count="$(sed -n 's/^pairs //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "paged_attn recording reported no pair count"
  pa_args=()
  while read -r _tag id part_name comb_name b hq hkv np mb ps d sp bm bk in_dt out_dt; do
    assemble_golden "$part_name" "$out/$part_name.tilebc" "$out/$part_name.cubin"
    assemble_golden "$comb_name" "$out/$comb_name.tilebc" "$out/$comb_name.cubin"
    pa_args+=("$out/$part_name.cubin" "$part_name" "$out/$comb_name.cubin" "$comb_name" \
      "$id" "$b" "$hq" "$hkv" "$np" "$mb" "$ps" "$d" "$sp" "$bm" "$bk" "$in_dt" "$out_dt")
  done < <(grep '^pair ' "$out/record.out")
  [ "${#pa_args[@]}" = "$((17 * count))" ] ||
    fail "paged_attn recording named plans for $((${#pa_args[@]} / 17)) of the $count pairs it recorded"
}
build_native "$root/std" "$work/paged_attn.bin" "$here/paged_attn_diff.dawn"
for m in paged-kv-drop-btable paged-kv-v-reads-k paged-kv-wrong-hkv paged-kv-drop-tail-mask \
  paged-kv-bad-subblk paged-kv-drop-empty-guard paged-kv-ignore-seq-len paged-kv-drop-log2e; do
  mutate_family_proj paged_attn "$m" "$work/pa-$m-tree"
  paged_attn_record "$work/pa-$m-out"
  rc=0
  device "$work/paged_attn.bin" "$gpu_name" "${pa_args[@]}" > "$work/pa-$m-out/device.out" 2> "$work/pa-$m-out/device.err" || rc=$?
  cat "$work/pa-$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/pa-$m-out/device.out")" = fail ] ||
    { cat "$work/pa-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    paged-kv-drop-btable)
      reds=("paged_attn bf16->f32 paged_g1_s4_bf16_f32 e2-shuffled-varlen" "paged_attn bf16->f32 paged_invariance page-permutation")
      greens=("paged_attn bf16->f32 paged_g6_mqa_bf16_f32 e1-exact-identity" "paged_attn bf16->bf16 paged_g4_bf16_bf16 e1-exact-identity") ;;
    paged-kv-v-reads-k)
      reds=("paged_attn bf16->f32 paged_g1_s4_bf16_f32 e2-shuffled-varlen" "paged_attn bf16->f32 paged_g3_bf16_f32 e2-shuffled-varlen")
      greens=("paged_attn bf16->f32 paged_g1_s4_bf16_f32 e4-vk-equal") ;;
    paged-kv-wrong-hkv)
      reds=("paged_attn bf16->f32 paged_g1_s4_bf16_f32 e1-exact-identity" "paged_attn bf16->f32 paged_g3_bf16_f32 e1-exact-identity")
      greens=("paged_attn bf16->f32 paged_g6_mqa_bf16_f32 e1-exact-identity" "paged_attn bf16->f32 paged_g6_mqa_bf16_f32 e2-shuffled-varlen") ;;
    paged-kv-drop-tail-mask)
      reds=("paged_attn bf16->f32 paged_g1_s4_bf16_f32 e2-shuffled-varlen" "paged_attn bf16->f32 paged_g3_bf16_f32 e2-shuffled-varlen")
      greens=("paged_attn bf16->f32 paged_g6_mqa_bf16_f32 e2-shuffled-varlen" "paged_attn bf16->f32 paged_g1_s4_bf16_f32 e1-exact-identity") ;;
    paged-kv-bad-subblk)
      reds=("paged_attn bf16->f32 paged_g5_p128_bf16_f32 e2-shuffled-varlen")
      greens=("paged_attn bf16->f32 paged_g1_s4_bf16_f32 e2-shuffled-varlen" "paged_attn bf16->f32 paged_g3_bf16_f32 e2-shuffled-varlen") ;;
    paged-kv-drop-empty-guard)
      reds=("paged_attn bf16->f32 paged_g7_empty_bf16_f32 e2-shuffled-varlen")
      greens=("paged_attn bf16->f32 paged_g6_mqa_bf16_f32 e2-shuffled-varlen" "paged_attn bf16->f32 paged_g1_s1_bf16_f32 e2-shuffled-varlen") ;;
    paged-kv-ignore-seq-len)
      reds=("paged_attn bf16->f32 paged_g1_s4_bf16_f32 e2-shuffled-varlen" "paged_attn bf16->f32 paged_g7_empty_bf16_f32 e2-shuffled-varlen")
      greens=("paged_attn bf16->f32 paged_g6_mqa_bf16_f32 e2-shuffled-varlen" "paged_attn bf16->f32 paged_g1_s4_bf16_f32 e1-exact-identity") ;;
    paged-kv-drop-log2e)
      reds=("paged_attn bf16->f32 paged_g1_s4_bf16_f32 e5-scale-log2e" "paged_attn bf16->f32 paged_g3_bf16_f32 e5-scale-log2e")
      greens=("paged_attn bf16->f32 paged_g1_s4_bf16_f32 e1-exact-identity" "paged_attn bf16->f32 paged_g6_mqa_bf16_f32 e1-exact-identity") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/pa-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/pa-$m-out/device.out" || fail "$m broke $want"
  done
  echo "PASS  mutant: $m (legal PagedAttention cubins rejected by ${reds[0]})"
done
prepare_family_proj paged_attn
paged_attn_record "$work/paged_attn"
rc=0
device "$work/paged_attn.bin" "$gpu_name" "${pa_args[@]}" > "$work/paged_attn.out" 2> "$work/paged_attn.err" || rc=$?
cat "$work/paged_attn.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/paged_attn.out")" = pass ] ||
  { cat "$work/paged_attn.err" >&2; fail "paged_attn independent reference disagreed"; }
for want in \
  "paged_attn bf16->bf16 paged_g1_bf16_bf16 e1-exact-identity" \
  "paged_attn bf16->f32 paged_g1_s1_bf16_f32 e1-exact-identity" \
  "paged_attn bf16->f32 paged_g1_s4_bf16_f32 e1-exact-identity" \
  "paged_attn bf16->bf16 paged_g2_bf16_bf16 e1-exact-identity" \
  "paged_attn bf16->f32 paged_g3_bf16_f32 e1-exact-identity" \
  "paged_attn bf16->bf16 paged_g4_bf16_bf16 e1-exact-identity" \
  "paged_attn bf16->f32 paged_g5_p128_bf16_f32 e1-exact-identity" \
  "paged_attn bf16->f32 paged_g6_mqa_bf16_f32 e1-exact-identity" \
  "paged_attn bf16->f32 paged_g7_empty_bf16_f32 e1-exact-identity" \
  "paged_attn f16->f16 paged_g8_f16_f16 e1-exact-identity" \
  "paged_attn bf16->f32 paged_invariance page-permutation"; do
  grep -Eq "^PASS $want different=0 sentinel=0 nonfinite=0 max-error=0\.0 " "$work/paged_attn.out" ||
    fail "paged_attn: $want must be bit-exact"
done
grep -Eq "^PASS paged_attn bf16->f32 paged_invariance s1-vs-s4 different=0 sentinel=0 nonfinite=0 " "$work/paged_attn.out" ||
  fail "paged_attn: S=1 vs S=4 split invariance check did not pass"
echo "PASS  paged_attn: PagedAttention Split-KV GQA decode exact, permutation-invariant, prefix-shared, and bounded on $gpu_name"

family_verdict=pass
family_summary="paged_attn:$(sed -n 's/^tiers //p' "$work/paged_attn.out" | tail -n 1) asm=$asm_probe"
