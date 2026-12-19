# GPU layer-2 fp8_gemm family runner (sourced by scripts/tile-gpu-diff/run.sh).
# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154

# Production FP8 (E4M3) Block-Scaled & OCP MXFP8 Tensor Core GEMM (GPU P0 N12).
# arch_floor = sm_90 (sm_86 is skipped at dispatch with skipped:arch_floor@sm_90):
#   - sm_90: run primary DeepSeek-V3 block-scaled track + 6 device mutants,
#            verify MXFP8 refuses at assembly (rc=5) with unsupported type f8E8M0FNU
#   - sm_100: run both tracks + all 8 device mutants
# Uses standalone L0-b scripts/tile-golden/families/fp8_gemm/kernels.dawn via
# prepare_family_proj / mutate_family_proj.
fp8_arch_num="${gpu_name#sm_}"
fp8_verify_refuse() { # kernel_tilebc, expect_diag
  local tbc="$1" diag="$2" rc=0
  "$tileiras" --gpu-name "$gpu_name" -o "$work/fp8-refuse.cubin" "$tbc" > "$work/fp8-refuse.log" 2>&1 || rc=$?
  [ "$rc" = 5 ] && grep -Fq "$diag" "$work/fp8-refuse.log" || {
    cat "$work/fp8-refuse.log" >&2
    fail "fp8_gemm arch-floor: expected rc=5 ($diag) on $gpu_name for $tbc, got rc=$rc"
  }
}
fp8_gemm_record() { # track, output_dir; fills fp8_args
  local trk="$1" out="$2" count ktrk id m n k tm tn tk odt
  mkdir -p "$out"
  "$root/bin/dawn" run "$fam_proj" -- --fp8-gemm-record-track "$trk" "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "fp8_gemm recording failed ($trk)"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "fp8_gemm recording reported no kernel count ($trk)"
  fp8_args=()
  while read -r _tag ktrk id m n k tm tn tk odt; do
    assemble_golden "$id" "$out/$id.tilebc" "$out/$id.cubin"
    fp8_args+=("$ktrk" "$id" "$out/$id.cubin" "$m" "$n" "$k" "$tm" "$tn" "$tk" "$odt")
  done < <(grep '^kernel ' "$out/record.out")
  [ "${#fp8_args[@]}" = "$((10 * count))" ] ||
    fail "fp8_gemm recording named plans for $((${#fp8_args[@]} / 10)) of $count kernels ($trk)"
}
build_native "$root/std" "$work/fp8_gemm.bin" "$here/fp8_gemm_diff.dawn"
fp8_run_track="block"
fp8_mutants=(fp8-blk-drop-sa fp8-blk-drop-sb fp8-blk-no-reset-mma fp8-blk-bad-k-scale-idx fp8-blk-bad-sb-n-idx fp8-blk-swap-ab)
if [ "$fp8_arch_num" -ge 100 ]; then
  fp8_run_track="all"
  fp8_mutants+=(fp8-mxfp8-swap-scales fp8-mxfp8-bad-k-scale)
else
  fp8_verify_refuse "$golden/fp8_mxfp8_gemm_sq_f32.tilebc" "unsupported type 'f8E8M0FNU'"
  echo "SKIP  fp8_gemm mxfp8: $gpu_name below sm_100 (refused rc=5 with unsupported type f8E8M0FNU)"
fi
for m in "${fp8_mutants[@]}"; do
  mutate_family_proj fp8_gemm "$m" "$work/fp8-$m-tree"
  case "$m" in
    fp8-mxfp8-*) m_trk="mxfp8" ;;
    *) m_trk="block" ;;
  esac
  fp8_gemm_record "$m_trk" "$work/fp8-$m-out"
  rc=0
  device "$work/fp8_gemm.bin" "$gpu_name" "${fp8_args[@]}" > "$work/fp8-$m-out/device.out" 2> "$work/fp8-$m-out/device.err" || rc=$?
  cat "$work/fp8-$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/fp8-$m-out/device.out")" = fail ] ||
    { cat "$work/fp8-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    fp8-blk-drop-sa)
      reds=("fp8_gemm block f32 fp8_blk_g1_sq_f32 e1-sa-only" "fp8_gemm block f32 fp8_blk_g4_longk_f32 e2-mantissa-14bit")
      greens=("fp8_gemm block f32 fp8_blk_g1_sq_f32 e1-sb-only" "fp8_gemm block f32 fp8_blk_g1_sq_f32 e1-unit-scale") ;;
    fp8-blk-drop-sb)
      reds=("fp8_gemm block f32 fp8_blk_g1_sq_f32 e1-sb-only")
      greens=("fp8_gemm block f32 fp8_blk_g1_sq_f32 e1-sa-only" "fp8_gemm block f32 fp8_blk_g1_sq_f32 e1-unit-scale") ;;
    fp8-blk-no-reset-mma)
      reds=("fp8_gemm block f32 fp8_blk_g4_longk_f32 e2-mantissa-14bit" "fp8_gemm block f32 fp8_blk_g1_sq_f32 e1-sa-only")
      greens=("fp8_gemm block f32 fp8_blk_g1_sq_f32 e1-unit-scale") ;;
    fp8-blk-bad-k-scale-idx)
      reds=("fp8_gemm block f32 fp8_blk_g1_sq_f32 e1-sa-only" "fp8_gemm block f32 fp8_blk_g4_longk_f32 e2-mantissa-14bit")
      greens=("fp8_gemm block f32 fp8_blk_g1_sq_f32 e1-unit-scale") ;;
    fp8-blk-bad-sb-n-idx)
      reds=("fp8_gemm block f32 fp8_blk_g3_tail_f32 e3-tail-poison" "fp8_gemm block f32 fp8_blk_g5_oddn_f32 e3-tail-poison")
      greens=("fp8_gemm block bf16 fp8_blk_g2_tn128_bf16 e1-exact-dyadic" "fp8_gemm block f32 fp8_blk_g1_sq_f32 e1-unit-scale") ;;
    fp8-blk-swap-ab)
      reds=("fp8_gemm block f32 fp8_blk_g4_longk_f32 e1-asym-swap")
      greens=("fp8_gemm block f32 fp8_blk_g1_sq_f32 e1-unit-scale") ;;
    fp8-mxfp8-swap-scales)
      reds=("fp8_gemm mxfp8 f32 fp8_mx_g6_sq_f32 e1-asym-scales")
      greens=("fp8_gemm mxfp8 f32 fp8_mx_g6_sq_f32 e1-unit-scale") ;;
    fp8-mxfp8-bad-k-scale)
      reds=("fp8_gemm mxfp8 f32 fp8_mx_g6_sq_f32 e1-asym-scales")
      greens=("fp8_gemm mxfp8 f32 fp8_mx_g6_sq_f32 e1-unit-scale") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/fp8-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/fp8-$m-out/device.out" || fail "$m broke $want"
  done
  echo "PASS  mutant: $m (legal FP8 GEMM cubin rejected by ${reds[0]})"
done
prepare_family_proj fp8_gemm
fp8_gemm_record "$fp8_run_track" "$work/fp8_gemm"
rc=0
device "$work/fp8_gemm.bin" "$gpu_name" "${fp8_args[@]}" > "$work/fp8_gemm.out" 2> "$work/fp8_gemm.err" || rc=$?
cat "$work/fp8_gemm.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/fp8_gemm.out")" = pass ] ||
  { cat "$work/fp8_gemm.err" >&2; fail "fp8_gemm independent reference disagreed"; }
grep -Eq "^PASS fp8_gemm block f32 fp8_blk_g4_longk_f32 e2-mantissa-14bit different=0 sentinel=0 nonfinite=0 max-error=0\.0 " "$work/fp8_gemm.out" ||
  fail "fp8_gemm: E2 14-bit mantissa probe must be 0-ULP exact"
fp8_tiers="$(sed -n 's/^tiers //p' "$work/fp8_gemm.out" | tail -n 1)"
if [ "$fp8_arch_num" -ge 100 ]; then
  fp8_gemm_summary="block+mxfp8:$fp8_tiers"
else
  fp8_gemm_summary="block:$fp8_tiers,SKIP:mxfp8(refused-rc5)"
fi
echo "PASS  fp8_gemm: FP8 GEMM oracle ($fp8_gemm_summary) verified on $gpu_name"

family_verdict=pass
family_summary="fp8_gemm:$fp8_gemm_summary asm=$asm_probe"
