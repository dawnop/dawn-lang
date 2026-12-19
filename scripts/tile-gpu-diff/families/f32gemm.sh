# GPU layer-2 f32gemm family runner (sourced by scripts/tile-gpu-diff/run.sh).
# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154

# F32-input / F32-accumulator GEMM (N1b). The contract is that the uploaded F32
# bit patterns are the numbers multiplied: no operand and no carried sum is
# quietly replaced by a TF32, F16 or BF16 one. The witness corpora of
# f32gemm_diff.dawn make that falsifiable at zero tolerance, so the faults below
# run first and each one has to turn a NAMED oracle red while leaving a control
# green. Unlike the f16 family, this one never writes the plan's tiles down: the
# recorder prints `tiles <kernel> <tm> <tn> <tk>` with the values the factory
# actually selected and the host derives its own expected group count, so the
# two sides disagree rather than agreeing on a stale constant.
f32gemm_record() { # output directory; fills f32gemm_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --f32gemm-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "f32gemm recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "f32gemm recording reported no kernel count"
  f32gemm_args=()
  for k in $(sed -n 's/^tiles \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    f32gemm_args+=("$out/$k.cubin" $(sed -n "s/^tiles $k //p" "$out/record.out"))
  done
  [ "${#f32gemm_args[@]}" = "$((4 * count))" ] ||
    fail "f32gemm recording named tiles for $((${#f32gemm_args[@]} / 4)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/f32gemm.bin" "$here/f32gemm_diff.dawn"
# A clean reference recording for the no-pad mechanism check below. It is
# read, never executed, so it does not reuse $work/f32gemm: that name is
# f32gemm_args's last writer for the clean device run after this loop.
f32gemm_record "$work/f32gemm-ref"
f32_tail4='f32gemm shape=4 301x203x299'
f32_whole0='f32gemm shape=0 256x256x256'
f32_short6='f32gemm shape=6 64x64x13'
for m in f32gemm-narrow-a f32gemm-narrow-b f32gemm-narrow-both f32gemm-carry-narrowed f32gemm-carry-zeroed \
  f16gemm-k-floor f16gemm-no-pad f16gemm-out-roundup f16gemm-scale-dropped f16gemm-bias-after-convert \
  f16gemm-relu-before-bias f16gemm-bias-short; do
  variant="$work/f32-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  f32gemm_record "$work/f32-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  if [ "$m" = f16gemm-no-pad ]; then
    # A lost PadZero is confined to the recordings it was removed from: only
    # `gemm_record_with`'s two operands lose their padding, so every `trace3`
    # identity .tilebc, which never calls it, must be byte-identical to the
    # clean reference, while at least one `trace4` (scale or bias) .tilebc
    # must move. Checked before the device ever runs, so a mutant that
    # happens to compile to the same bytes cannot be mistaken below for one
    # that ran and left the answer unchanged.
    moved=0
    for q in 0 1 2 3 4 5 6; do
      cmp -s "$work/f32gemm-ref/f32gemm_${q}_identity.tilebc" "$work/f32-$m-out/f32gemm_${q}_identity.tilebc" ||
        fail "$m moved an identity .tilebc, which never calls PadZero"
      for tier in scale bias; do
        cmp -s "$work/f32gemm-ref/f32gemm_${q}_${tier}.tilebc" "$work/f32-$m-out/f32gemm_${q}_${tier}.tilebc" || moved=1
      done
    done
    [ "$moved" = 1 ] || fail "$m left every padded-operand .tilebc unchanged on $gpu_name: the mutation did not compile"
  fi
  rc=0
  device "$work/f32gemm.bin" "$gpu_name" "${f32gemm_args[@]}" > "$work/f32-$m-out/device.out" 2> "$work/f32-$m-out/device.err" || rc=$?
  cat "$work/f32-$m-out/device.out"
  if [ "$m" = f16gemm-no-pad ]; then
    # The F32 plans decide whether this fault can be seen at all. With the
    # N1b plans (256x128x64 on sm_100) the removed PadZero read past the live
    # matrix and landed on the poison sentinel there (shape 64x64x17's scale
    # and bias tiers went nonfinite), while the same recompiled .tilebc
    # (confirmed to move above) answered identically to the clean
    # implementation on sm_90 and sm_86. With the N2 plans (64x64x16 FFMA
    # kernels on sm_90 and sm_100) sm_100 answers identically too, on the
    # seven shapes here and on eight more probed once (K from 16 to 100,
    # M and N overhangs up to 63 rows). That is tileiras 13.5.37 codegening
    # a NoPadding boundary load of an F32 kernel safely at these tiles, not
    # a corpus blind to the fault. The fault is still held to a numeric fail
    # on sm_100 by the F16 family above, whose plan reads past the matrix
    # there, so a clean run here is reported as SKIP, never as PASS.
    if [ "$rc" != 0 ] && [ "$(verdict_of "$work/f32-$m-out/device.out")" = fail ]; then
      grep -Eq '^FAIL f32gemm shape=[0-9]+ [0-9x]+ (scale|bias) ' "$work/f32-$m-out/device.out" ||
        { cat "$work/f32-$m-out/device.err" >&2; fail "$m failed without naming a padded-operand entry on $gpu_name"; }
      ! grep -Eq '^FAIL f32gemm shape=[0-9]+ [0-9x]+ (witness-a|witness-b|single-a|single-b|lattice-a|lattice-b|general) ' \
        "$work/f32-$m-out/device.out" ||
        fail "$m reached an entry whose padding it never removed on $gpu_name"
      echo "PASS  mutant: $m (a padded-operand entry read the poison sentinel on $gpu_name)"
    elif [ "$rc" = 0 ] && [ "$(verdict_of "$work/f32-$m-out/device.out")" = pass ]; then
      echo "SKIP  mutant: $m (.tilebc moved for a padded-operand entry on $gpu_name but the answer did not; the F16 family above holds the same removal to a numeric fail on sm_100, so this is tileiras's boundary-load codegen for these F32 plans, not a blind corpus)"
    else
      cat "$work/f32-$m-out/device.err" >&2
      fail "$m produced neither a clean pass nor a named padded-operand fail on $gpu_name"
    fi
    continue
  fi
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/f32-$m-out/device.out")" = fail ] ||
    { cat "$work/f32-$m-out/device.err" >&2; fail "$m did not fail numerically on the F32 corpus"; }
  # An operand narrowed on one side must leave the other side's witnesses
  # alone: that is what separates "the inputs lost bits" from "the answer is
  # wrong somehow". narrow-both has no green control and says so.
  case "$m" in
    f32gemm-narrow-a)
      reds=("$f32_tail4 witness-a" "$f32_tail4 single-a" "$f32_tail4 lattice-a")
      greens=("$f32_tail4 witness-b" "$f32_tail4 single-b" "$f32_tail4 lattice-b") ;;
    f32gemm-narrow-b)
      reds=("$f32_tail4 witness-b" "$f32_tail4 single-b" "$f32_tail4 lattice-b")
      greens=("$f32_tail4 witness-a" "$f32_tail4 single-a" "$f32_tail4 lattice-a") ;;
    f32gemm-narrow-both)
      reds=("$f32_tail4 witness-a" "$f32_tail4 witness-b" "$f32_tail4 single-a" "$f32_tail4 single-b" "$f32_tail4 lattice-a" "$f32_tail4 lattice-b")
      greens=() ;;
    f32gemm-carry-narrowed|f32gemm-carry-zeroed)
      reds=("$f32_tail4 lattice-a" "$f32_tail4 lattice-b")
      greens=("$f32_short6 lattice-a" "$f32_short6 lattice-b") ;;
    f16gemm-k-floor)
      reds=("$f32_tail4 lattice-a"); greens=("$f32_whole0 lattice-a") ;;
    f16gemm-scale-dropped)
      reds=("$f32_tail4 scale"); greens=("$f32_tail4 bias" "$f32_tail4 lattice-a") ;;
    *)
      reds=("$f32_tail4 bias"); greens=("$f32_tail4 lattice-a") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/f32-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/f32-$m-out/device.out" || fail "$m broke $want"
  done
  # An output extent rounded up to the tile writes exactly the lanes between
  # the live matrix and the rounded one, so the sentinels it covers are
  # countable from the plan the recorder reported: no number is written here.
  if [ "$m" = f16gemm-out-roundup ]; then
    python3 - "$work/f32-$m-out/device.out" "$work/f32-$m-out/record.out" <<'PYROUNDUP'
import re, sys
text = open(sys.argv[1]).read()
tiles = dict((n, tuple(int(v) for v in rest.split()))
             for n, rest in re.findall(r'^tiles (\S+) (.*)$', open(sys.argv[2]).read(), re.M))
for q, (m, n) in enumerate([(256, 256), (301, 256), (256, 203), (256, 256), (301, 203), (64, 64), (64, 64)]):
    tm, tn, _tk = tiles[f'f32gemm_{q}_bias']
    over = -(-m // tm) * tm * (-(-n // tn) * tn) - m * n
    # A shape the plan's tiles already cover exactly has nothing to round up,
    # so its answer must be unchanged rather than merely red.
    if over == 0:
        if not re.search(rf'^PASS f32gemm shape={q} .* bias ', text, re.M):
            raise SystemExit(f'out-roundup moved shape {q}, which its tiles cover exactly')
        continue
    match = re.search(rf'^FAIL f32gemm shape={q} .* bias .* sentinel=(\d+) ', text, re.M)
    if not match or int(match[1]) != over:
        raise SystemExit(f'out-roundup must cover {over} sentinel lanes at shape {q}')
PYROUNDUP
  fi
  if [ "$m" = f16gemm-bias-short ]; then
    python3 - "$work/f32-$m-out/device.out" <<'PYORACLE'
import re, sys
text = open(sys.argv[1]).read()
for q, m in [(0,256),(1,301),(2,256),(3,256),(4,301),(5,64)]:
    match = re.search(rf'^FAIL f32gemm shape={q} .* bias different=(\d+) sentinel=0 last-column=(\d+) nonfinite=0 ', text, re.M)
    if not match or not 0 < int(match[1]) == int(match[2]) <= m:
        raise SystemExit('bias-short must change only the final column')
PYORACLE
  fi
  echo "PASS  mutant: $m (legal F32 GEMM cubins rejected by ${reds[0]:-a padded-operand entry})"
done
f32gemm_record "$work/f32gemm"
rc=0
device "$work/f32gemm.bin" "$gpu_name" "${f32gemm_args[@]}" > "$work/f32gemm.out" 2> "$work/f32gemm.err" || rc=$?
cat "$work/f32gemm.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/f32gemm.out")" = pass ] ||
  { cat "$work/f32gemm.err" >&2; fail "f32gemm independent reference disagreed"; }
# The whole knife in one assertion: on the shape that is a multiple of no
# tile, each of the four F32-only witnesses answers with zero differing lanes
# AND a maximum error of exactly zero. "Within a bound" is not the claim.
for want in witness-a witness-b single-a single-b; do
  grep -Eq "^PASS f32gemm shape=4 301x203x299 $want different=0 .* max-error=0\.0 " "$work/f32gemm.out" ||
    fail "f32gemm: $want must be exact, not merely within a bound"
done
echo "PASS  f32gemm: F32 operands kept all 24 significand bits through the MMA on $gpu_name"

family_verdict=pass
family_summary="f32gemm:$(sed -n 's/^tiers //p' "$work/f32gemm.out" | tail -n 1) asm=$asm_probe"
