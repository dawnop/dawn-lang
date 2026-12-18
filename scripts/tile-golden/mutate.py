#!/usr/bin/env python3
"""Apply one tile-golden mutant's edit to a copy of the repository tree.

    scripts/tile-golden/mutate.py <mutant> <tree-root>

The anchors used to be run.sh arguments: each mutant block handed its old and
new text to `mutant_project`, which passed them to a `patch_pkg` heredoc that
refused a non-unique match. That was correct but self-once: a rewrite of
packages/tileir was noticed only when the tile-golden shard holding that
mutant next ran, and the shards run only on pushes that touch the tile paths
(#254, after #249 found the same gap in delete-contract). Declared here, in
the registry shape mutation-anchor-preflight.py discovers, the same anchors
have two consumers: run.sh applies one mutant per forked package, and the
preflight proves every one exactly-once before any build.

What each mutant claims, and how it has to go red, stays in run.sh beside
its assertions; the keys here are the names run.sh's `mutants` list and
matrix.txt use, in the same order. A mutant is an ordered tuple of edits,
each applied to the text the previous one left, with paths relative to the
tree root: run.sh forks packages/tileir to `<tree>/packages/tileir`, and
copies kernels.dawn to `<tree>/scripts/tile-golden/` for the mutant that edits
a kernel.

Changing this file changes the tile input digest (scripts/tile-gpu-diff/
inputs.py hashes everything under scripts/tile-golden), so it needs a new
layer-2 ledger line like any other tile-path change.
"""

from pathlib import Path
import sys

RENDER = "packages/tileir/src/render.dawn"
DEV = "packages/tileir/src/dev.dawn"
BYTECODE = "packages/tileir/src/bytecode.dawn"
PROG = "packages/tileir/src/prog.dawn"
LOWER = "packages/tileir/src/lower.dawn"
KERNELS = "scripts/tile-golden/kernels.dawn"

MUTATIONS = {
    'f16gemm-acc-f16': (('scripts/tile-golden/kernels.dawn', 'fn gemm_mma(a: Tile[F16], b: Tile[F16], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b, acc)', 'fn gemm_mma(a: Tile[F16], b: Tile[F16], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b, acc.to(F16)).to(F32)'),),
    'f16gemm-k-floor': (('scripts/tile-golden/kernels.dawn', 'for k in d_range(0, k_blocks(shape.k, cfg.tk)) { acc = gemm_mma', 'for k in d_range(0, shape.k / cfg.tk) { acc = gemm_mma'),),
    'f16gemm-bias-after-convert': (('scripts/tile-golden/kernels.dawn', '  max(acc + load_at(bias, [idx_const(0)]), f_const(F32, f32(0.0))).to(BF16)', '  max(acc.to(BF16) + load_at(bias, [idx_const(0)]).to(BF16), f_const(F32, f32(0.0)).to(BF16))'),),
    'f16gemm-relu-before-bias': (('scripts/tile-golden/kernels.dawn', '  max(acc + load_at(bias, [idx_const(0)]), f_const(F32, f32(0.0))).to(BF16)', '  (max(acc, f_const(F32, f32(0.0))) + load_at(bias, [idx_const(0)])).to(BF16)'),),
    'f16gemm-scale-dropped': (('scripts/tile-golden/kernels.dawn', 'fn gemm_scale(acc: Tile[F32], alpha: Param[F32]) -> Tile[F32] !Dev = acc * scalar(alpha)', 'fn gemm_scale(acc: Tile[F32], alpha: Param[F32]) -> Tile[F32] !Dev = acc'),),
    'f16gemm-no-pad': (('scripts/tile-golden/kernels.dawn', '  let (p, _e) = trace4(name,\n    In(dt, cells([shape.m, shape.k], [c.tm, c.tk], along = [Axis(0), Free])),\n    In(dt, cells([shape.k, shape.n], [c.tk, c.tn], along = [Free, Axis(1)])),\n    extra,', '  let (p, _e) = trace4(name,\n    In(dt, cells([shape.m, shape.k], [c.tm, c.tk], pad = NoPadding, along = [Axis(0), Free])),\n    In(dt, cells([shape.k, shape.n], [c.tk, c.tn], pad = NoPadding, along = [Free, Axis(1)])),\n    extra,'),),
    'f16gemm-out-roundup': (('scripts/tile-golden/kernels.dawn', '    Out(out, cells([shape.m, shape.n], [c.tm, c.tn])),\n    (a, b, x, o) =>', '    Out(out, cells([(shape.m + c.tm - 1) / c.tm * c.tm, (shape.n + c.tn - 1) / c.tn * c.tn], [c.tm, c.tn])),\n    (a, b, x, o) =>'),),
    'f16gemm-bias-short': (('scripts/tile-golden/kernels.dawn', 'fn gemm_bias_arg(shape: MmShape, tn: Int) -> Arg[F32] = In(F32, cells([1, shape.n], [1, tn], along = [Free, Axis(1)]))', 'fn gemm_bias_arg(shape: MmShape, tn: Int) -> Arg[F32] = In(F32, cells([1, shape.n - 1], [1, tn], along = [Free, Axis(1)]))'),),
    'f32gemm-narrow-a': (('scripts/tile-golden/kernels.dawn', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b, acc)', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a.to(TF32).to(F32), b, acc)'),),
    'f32gemm-narrow-b': (('scripts/tile-golden/kernels.dawn', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b, acc)', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b.to(TF32).to(F32), acc)'),),
    'f32gemm-narrow-both': (('scripts/tile-golden/kernels.dawn', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b, acc)', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a.to(TF32).to(F32), b.to(TF32).to(F32), acc)'),),
    'f32gemm-carry-narrowed': (('scripts/tile-golden/kernels.dawn', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b, acc)', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b, acc.to(TF32).to(F32))'),),
    'f32gemm-carry-zeroed': (('scripts/tile-golden/kernels.dawn', 'k_blocks(shape.k, cfg.tk)) { acc = gemm_mma(load_at(a, [k]), load_at(b, [k]), acc) }', 'k_blocks(shape.k, cfg.tk)) { acc = gemm_mma(load_at(a, [k]), load_at(b, [k]), gemm_zero(dt, [cfg.tm, cfg.tn])) }'),),

    'rmsnorm-div-padded-d': ((KERNELS,
        'fn rmsnorm_denom(dim: Int, _out_tile: Int) -> Tile[F32] !Dev =\n  f_const(F32, f32(to_float(dim)))',
        'fn rmsnorm_denom(_dim: Int, out_tile: Int) -> Tile[F32] !Dev =\n  f_const(F32, f32(to_float(out_tile)))'),),
    'rmsnorm-drop-eps': ((KERNELS,
        'fn rmsnorm_rms(sq: Tile[F32], dim: Int, out_tile: Int, eps: Param[F32]) -> Tile[F32] !Dev =\n  sqrt(sq / rmsnorm_denom(dim, out_tile) + scalar(eps))',
        'fn rmsnorm_rms(sq: Tile[F32], dim: Int, out_tile: Int, _eps: Param[F32]) -> Tile[F32] !Dev =\n  sqrt(sq / rmsnorm_denom(dim, out_tile))'),),
    'rmsnorm-eps-outside-sqrt': ((KERNELS,
        'fn rmsnorm_rms(sq: Tile[F32], dim: Int, out_tile: Int, eps: Param[F32]) -> Tile[F32] !Dev =\n  sqrt(sq / rmsnorm_denom(dim, out_tile) + scalar(eps))',
        'fn rmsnorm_rms(sq: Tile[F32], dim: Int, out_tile: Int, eps: Param[F32]) -> Tile[F32] !Dev =\n  sqrt(sq / rmsnorm_denom(dim, out_tile)) + scalar(eps)'),),
    'rmsnorm-narrow-acc': ((KERNELS,
        'fn rmsnorm_chunk_sq[D](_dt: Dtype[D], h: Tile[F32], block: Int) -> Tile[F32] !Dev =\n  reduce_sum(reshape(h * h, [block]), dim = 0)',
        'fn rmsnorm_chunk_sq[D](dt: Dtype[D], h: Tile[F32], block: Int) -> Tile[F32] !Dev = {\n  let hn = h.to(dt)\n  reduce_sum(reshape(mul(hn, hn), [block]), dim = 0).to(F32)\n}'),),
    'rmsnorm-drop-gamma': ((KERNELS,
        'fn rmsnorm_apply[D](_dt: Dtype[D], h: Tile[F32], rms: Tile[F32], g: Tile[F32]) -> Tile[F32] !Dev =\n  (h / rms) * g',
        'fn rmsnorm_apply[D](_dt: Dtype[D], h: Tile[F32], rms: Tile[F32], _g: Tile[F32]) -> Tile[F32] !Dev =\n  h / rms'),),
    'rmsnorm-early-narrow': ((KERNELS,
        'fn rmsnorm_apply[D](_dt: Dtype[D], h: Tile[F32], rms: Tile[F32], g: Tile[F32]) -> Tile[F32] !Dev =\n  (h / rms) * g',
        'fn rmsnorm_apply[D](dt: Dtype[D], h: Tile[F32], rms: Tile[F32], g: Tile[F32]) -> Tile[F32] !Dev =\n  (h / rms).to(dt).to(F32) * g.to(dt).to(F32)'),),
    'rmsnorm-drop-residual': ((KERNELS,
        'fn rmsnorm_residual[D](x: Tile[D], res: Tile[D]) -> Tile[F32] !Dev =\n  x.to(F32) + res.to(F32)',
        'fn rmsnorm_residual[D](x: Tile[D], _res: Tile[D]) -> Tile[F32] !Dev =\n  x.to(F32)'),),
    'rmsnorm-out-roundup': ((KERNELS,
        'fn rmsnorm_out_cells(rows: Int, dim: Int, out_tile: Int) -> Cells =\n  cells([rows, dim], [1, out_tile])',
        'fn rmsnorm_out_cells(rows: Int, _dim: Int, out_tile: Int) -> Cells =\n  cells([rows, out_tile], [1, out_tile])'),),
    'rmsnorm-pad-posinf': ((KERNELS,
        'fn rmsnorm_in_cells(rows: Int, dim: Int, block: Int) -> Cells =\n  cells([rows, dim], [1, block], along = [Axis(0), Free], pad = PadZero)',
        'fn rmsnorm_in_cells(rows: Int, dim: Int, block: Int) -> Cells =\n  cells([rows, dim], [1, block], along = [Axis(0), Free], pad = PadPosInf)'),),
    'rmsnorm-no-pad': ((KERNELS,
        'fn rmsnorm_in_cells(rows: Int, dim: Int, block: Int) -> Cells =\n  cells([rows, dim], [1, block], along = [Axis(0), Free], pad = PadZero)',
        'fn rmsnorm_in_cells(rows: Int, dim: Int, block: Int) -> Cells =\n  cells([rows, dim], [1, block], along = [Axis(0), Free], pad = NoPadding)'),),
    'rmsnorm-use-rsqrt': (
        (KERNELS,
            'fn rmsnorm_rms(sq: Tile[F32], dim: Int, out_tile: Int, eps: Param[F32]) -> Tile[F32] !Dev =\n  sqrt(sq / rmsnorm_denom(dim, out_tile) + scalar(eps))',
            'fn rmsnorm_rms(sq: Tile[F32], dim: Int, out_tile: Int, eps: Param[F32]) -> Tile[F32] !Dev =\n  rsqrt(sq / rmsnorm_denom(dim, out_tile) + scalar(eps))'),
        (KERNELS,
            'fn rmsnorm_apply[D](_dt: Dtype[D], h: Tile[F32], rms: Tile[F32], g: Tile[F32]) -> Tile[F32] !Dev =\n  (h / rms) * g',
            'fn rmsnorm_apply[D](_dt: Dtype[D], h: Tile[F32], rms: Tile[F32], g: Tile[F32]) -> Tile[F32] !Dev =\n  (h * rms) * g'),
    ),

    'softmax-no-max-subtract': ((KERNELS,
        'fn softmax_shift(t: Tile[F32], m: Tile[F32]) -> Tile[F32] !Dev =\n  t - m',
        'fn softmax_shift(t: Tile[F32], _m: Tile[F32]) -> Tile[F32] !Dev =\n  t'),),
    'softmax-pad-zero': ((KERNELS,
        'fn softmax_in_cells(rows: Int, cols: Int, block: Int) -> Cells =\n  cells([rows, cols], [1, block], along = [Axis(0), Free], pad = PadNegInf)',
        'fn softmax_in_cells(rows: Int, cols: Int, block: Int) -> Cells =\n  cells([rows, cols], [1, block], along = [Axis(0), Free], pad = PadZero)'),),
    'softmax-pad-posinf': ((KERNELS,
        'fn softmax_in_cells(rows: Int, cols: Int, block: Int) -> Cells =\n  cells([rows, cols], [1, block], along = [Axis(0), Free], pad = PadNegInf)',
        'fn softmax_in_cells(rows: Int, cols: Int, block: Int) -> Cells =\n  cells([rows, cols], [1, block], along = [Axis(0), Free], pad = PadPosInf)'),),
    'softmax-no-pad': ((KERNELS,
        'fn softmax_in_cells(rows: Int, cols: Int, block: Int) -> Cells =\n  cells([rows, cols], [1, block], along = [Axis(0), Free], pad = PadNegInf)',
        'fn softmax_in_cells(rows: Int, cols: Int, block: Int) -> Cells =\n  cells([rows, cols], [1, block], along = [Axis(0), Free], pad = NoPadding)'),),
    'softmax-online-drop-alpha': ((KERNELS,
        'fn softmax_online_add[D](_dt: Dtype[D], l: Tile[F32], alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  l * alpha + sum_blk',
        'fn softmax_online_add[D](_dt: Dtype[D], l: Tile[F32], _alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  l + sum_blk'),),
    'softmax-online-zero-alpha': ((KERNELS,
        'fn softmax_online_add[D](_dt: Dtype[D], l: Tile[F32], alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  l * alpha + sum_blk',
        'fn softmax_online_add[D](_dt: Dtype[D], _l: Tile[F32], _alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  sum_blk'),),
    'softmax-causal-drop-mask': ((KERNELS,
        'fn softmax_apply_causal(raw: Tile[F32], k: Idx, block: Int, offset: Param[I32]) -> Tile[F32] !Dev = {\n  let col_j = coord(k * idx_const(block), [1, block], 1, 1)\n  let limit = softmax_causal_limit(offset)\n  select(softmax_causal_mask(col_j, limit), raw, f_const(F32, f32(-INFINITY)))\n}',
        'fn softmax_apply_causal(raw: Tile[F32], _k: Idx, _block: Int, _offset: Param[I32]) -> Tile[F32] !Dev =\n  raw'),),
    'softmax-causal-strict-lt': ((KERNELS,
        'fn softmax_causal_mask(col_j: Tile[I32], limit: Tile[I32]) -> Tile[Bool] !Dev =\n  le_i(col_j, limit)',
        'fn softmax_causal_mask(col_j: Tile[I32], limit: Tile[I32]) -> Tile[Bool] !Dev =\n  lt_i(col_j, limit)'),),
    'softmax-causal-drop-offset': ((KERNELS,
        'fn softmax_causal_limit(offset: Param[I32]) -> Tile[I32] !Dev =\n  add_i(idx_as_tile(block_id(0)), scalar(offset))',
        'fn softmax_causal_limit(_offset: Param[I32]) -> Tile[I32] !Dev =\n  idx_as_tile(block_id(0))'),),
    'softmax-narrow-acc': (
        (KERNELS,
         'fn softmax_chunk_sum[D](_dt: Dtype[D], ex: Tile[F32], block: Int) -> Tile[F32] !Dev =\n  reduce_sum(reshape(ex, [block]), dim = 0)',
         'fn softmax_chunk_sum[D](dt: Dtype[D], ex: Tile[F32], block: Int) -> Tile[F32] !Dev =\n  reduce_sum(reshape(ex.to(dt), [block]), dim = 0).to(F32)'),
        (KERNELS,
         'fn softmax_online_add[D](_dt: Dtype[D], l: Tile[F32], alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  l * alpha + sum_blk',
         'fn softmax_online_add[D](dt: Dtype[D], l: Tile[F32], alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  add(mul(l.to(dt), alpha.to(dt)), sum_blk.to(dt)).to(F32)'),
    ),
    'softmax-out-roundup': ((KERNELS,
        'fn softmax_out_cells(rows: Int, cols: Int, out_tile: Int) -> Cells =\n  cells([rows, cols], [1, out_tile])',
        'fn softmax_out_cells(rows: Int, _cols: Int, out_tile: Int) -> Cells =\n  cells([rows, out_tile], [1, out_tile])'),),

    'rope-sign-flip-y0': ((KERNELS,
        'fn rope_rot_y0[D](_dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  x0 * c - x1 * s',
        'fn rope_rot_y0[D](_dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  x0 * c + x1 * s'),),
    'rope-sign-flip-y1': ((KERNELS,
        'fn rope_rot_y1[D](_dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  x0 * s + x1 * c',
        'fn rope_rot_y1[D](_dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  x1 * c - x0 * s'),),
    'rope-swap-cos-sin': ((KERNELS,
        'fn rope_trig_pair(cs: Param[F32], sn: Param[F32], pos_offset: Param[I32], max_seq: Int, block_s: Int,\n  half_d: Int) -> (Tile[F32], Tile[F32]) !Dev =\n  (rope_trig_prep(rope_trig_tile(cs, pos_offset, max_seq, block_s, half_d)),\n    rope_trig_prep(rope_trig_tile(sn, pos_offset, max_seq, block_s, half_d)))',
        'fn rope_trig_pair(cs: Param[F32], sn: Param[F32], pos_offset: Param[I32], max_seq: Int, block_s: Int,\n  half_d: Int) -> (Tile[F32], Tile[F32]) !Dev =\n  (rope_trig_prep(rope_trig_tile(sn, pos_offset, max_seq, block_s, half_d)),\n    rope_trig_prep(rope_trig_tile(cs, pos_offset, max_seq, block_s, half_d)))'),),
    'rope-drop-pos-offset': ((KERNELS,
        'fn rope_trig_row(pos_offset: Param[I32], block_s: Int) -> Idx !Dev =\n  tile_at(block_id(1), block_s) + idx_of(scalar(pos_offset))',
        'fn rope_trig_row(_pos_offset: Param[I32], block_s: Int) -> Idx !Dev =\n  tile_at(block_id(1), block_s)'),),
    'rope-offset-as-tile': ((KERNELS,
        'fn rope_trig_row(pos_offset: Param[I32], block_s: Int) -> Idx !Dev =\n  tile_at(block_id(1), block_s) + idx_of(scalar(pos_offset))',
        'fn rope_trig_row(pos_offset: Param[I32], block_s: Int) -> Idx !Dev =\n  tile_at(block_id(1), block_s) + tile_at(idx_of(div_i(scalar(pos_offset), i_const(block_s))), block_s)'),),
    'rope-half-as-interleaved': ((KERNELS,
        'rope_record_impl(name, dt, out, arch, shape, false, plan, at)',
        'rope_record_impl(name, dt, out, arch, shape, true, plan, at)'),),
    'rope-interleaved-as-half': ((KERNELS,
        'rope_record_impl(name, dt, out, arch, shape, true, plan, at)',
        'rope_record_impl(name, dt, out, arch, shape, false, plan, at)'),),
    'rope-narrow-rotate': (
        (KERNELS,
         'fn rope_rot_y0[D](_dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  x0 * c - x1 * s',
         'fn rope_rot_y0[D](dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  sub(mul(x0.to(dt), c.to(dt)), mul(x1.to(dt), s.to(dt))).to(F32)'),
        (KERNELS,
         'fn rope_rot_y1[D](_dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  x0 * s + x1 * c',
         'fn rope_rot_y1[D](dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  add(mul(x0.to(dt), s.to(dt)), mul(x1.to(dt), c.to(dt))).to(F32)'),
    ),
    'rope-out-roundup': ((KERNELS,
        'fn rope_out_cells(bh: Int, seq: Int, head_dim: Int, block_s: Int) -> Cells =\n  cells([bh, seq, head_dim], [1, block_s, head_dim], along = [Axis(0), Axis(1), Axis(2)], squeeze = [0])',
        'fn rope_out_cells(bh: Int, seq: Int, head_dim: Int, block_s: Int) -> Cells =\n  cells([bh, k_blocks(seq, block_s) * block_s, head_dim], [1, block_s, head_dim], along = [Axis(0), Axis(1), Axis(2)], squeeze = [0])'),),
    'rope-trig-narrow-bf16': ((KERNELS,
        'fn rope_trig_prep(t: Tile[F32]) -> Tile[F32] !Dev =\n  t',
        'fn rope_trig_prep(t: Tile[F32]) -> Tile[F32] !Dev =\n  t.to(BF16).to(F32)'),),
    'rope-drop-y1-store': (
        (KERNELS,
         'fn rope_half_store_y1[O](out: Param[O], y1: Tile[O]) -> Unit !Dev =\n  store_sub(out, [0, 1], y1)',
         'fn rope_half_store_y1[O](_out: Param[O], _y1: Tile[O]) -> Unit !Dev =\n  ()'),
        (KERNELS,
         'fn rope_interleaved_cat[D](y0: Tile[D], y1: Tile[D]) -> Tile[D] !Dev =\n  cat(y0, y1, 2)',
         'fn rope_interleaved_cat[D](y0: Tile[D], _y1: Tile[D]) -> Tile[D] !Dev =\n  cat(y0, y0, 2)'),
    ),

    'swiglu-drop-silu': ((KERNELS,
        'fn swiglu_silu[D](_dt: Dtype[D], gf: Tile[F32]) -> Tile[F32] !Dev =\n  gf / swiglu_denom(gf)',
        'fn swiglu_silu[D](_dt: Dtype[D], gf: Tile[F32]) -> Tile[F32] !Dev =\n  gf'),),
    'swiglu-swap-gate-up': ((KERNELS,
        'fn swiglu_math[D, O](dt: Dtype[D], g: Tile[D], u: Tile[D], out_dt: Dtype[O]) -> Tile[O] !Dev = {\n  let gf = g.to(F32)\n  let uf = u.to(F32)\n  swiglu_cast_out(swiglu_mul(dt, swiglu_silu(dt, gf), uf), out_dt)\n}',
        'fn swiglu_math[D, O](dt: Dtype[D], g: Tile[D], u: Tile[D], out_dt: Dtype[O]) -> Tile[O] !Dev = {\n  let gf = u.to(F32)\n  let uf = g.to(F32)\n  swiglu_cast_out(swiglu_mul(dt, swiglu_silu(dt, gf), uf), out_dt)\n}'),),
    'swiglu-exp-pos-sign': ((KERNELS,
        'fn swiglu_exp_arg(gf: Tile[F32]) -> Tile[F32] !Dev =\n  -gf',
        'fn swiglu_exp_arg(gf: Tile[F32]) -> Tile[F32] !Dev =\n  gf'),),
    'swiglu-drop-one': ((KERNELS,
        'fn swiglu_denom(gf: Tile[F32]) -> Tile[F32] !Dev =\n  f_const(F32, f32(1.0)) + exp(swiglu_exp_arg(gf))',
        'fn swiglu_denom(gf: Tile[F32]) -> Tile[F32] !Dev =\n  exp(swiglu_exp_arg(gf))'),),
    'swiglu-drop-up': ((KERNELS,
        'fn swiglu_mul[D](_dt: Dtype[D], s: Tile[F32], uf: Tile[F32]) -> Tile[F32] !Dev =\n  s * uf',
        'fn swiglu_mul[D](_dt: Dtype[D], s: Tile[F32], _uf: Tile[F32]) -> Tile[F32] !Dev =\n  s'),),
    'swiglu-packed-pad-offset': ((KERNELS,
        'fn swiglu_packed_up_offset(dim: Int) -> Int =\n  dim',
        'fn swiglu_packed_up_offset(dim: Int) -> Int =\n  swiglu_ceil_pow2(dim)'),),
    'swiglu-packed-wrong-stride': ((KERNELS,
        'fn swiglu_packed_stride(dim: Int) -> Int =\n  2 * dim',
        'fn swiglu_packed_stride(dim: Int) -> Int =\n  dim'),),
    'swiglu-narrow-silu': ((KERNELS,
        'fn swiglu_silu[D](_dt: Dtype[D], gf: Tile[F32]) -> Tile[F32] !Dev =\n  gf / swiglu_denom(gf)',
        'fn swiglu_silu[D](dt: Dtype[D], gf: Tile[F32]) -> Tile[F32] !Dev =\n  gf / add(f_const(F32, f32(1.0)).to(dt), exp(swiglu_exp_arg(gf)).to(dt)).to(F32)'),),
    'swiglu-early-narrow-mul': ((KERNELS,
        'fn swiglu_mul[D](_dt: Dtype[D], s: Tile[F32], uf: Tile[F32]) -> Tile[F32] !Dev =\n  s * uf',
        'fn swiglu_mul[D](dt: Dtype[D], s: Tile[F32], uf: Tile[F32]) -> Tile[F32] !Dev =\n  (s * uf).to(dt).to(F32)'),),
    'swiglu-narrow-trunc': ((KERNELS,
        'fn swiglu_cast_out[O](y: Tile[F32], out_dt: Dtype[O]) -> Tile[O] !Dev =\n  y.to(out_dt)',
        'fn swiglu_cast_out[O](y: Tile[F32], out_dt: Dtype[O]) -> Tile[O] !Dev =\n  if dtype_name(out_dt) == "f32" { y.to(out_dt) } else { float_to_float(y, out_dt, rounding = TowardZero) }'),),
    'swiglu-out-roundup': ((KERNELS,
        'fn swiglu_out_cells(rows: Int, dim: Int, bm: Int, bd: Int) -> Cells =\n  cells([rows, dim], [bm, bd])',
        'fn swiglu_out_cells(rows: Int, dim: Int, bm: Int, bd: Int) -> Cells =\n  cells([k_blocks(rows, bm) * bm, k_blocks(dim, bd) * bd], [bm, bd])'),),

    'gqa-fa-drop-scale': ((KERNELS,
        'fn gqa_fa_score_scale(raw: Tile[F32], log2_scale: Tile[F32]) -> Tile[F32] !Dev =\n  raw * log2_scale',
        'fn gqa_fa_score_scale(raw: Tile[F32], log2_scale: Tile[F32]) -> Tile[F32] !Dev =\n  raw'),),

    'gqa-fa-drop-log2e': ((KERNELS,
        'fn gqa_fa_log2_scale(scale: Param[F32]) -> Tile[F32] !Dev =\n  scalar(scale) * f_const(F32, f32(1.4426950408889634))',
        'fn gqa_fa_log2_scale(scale: Param[F32]) -> Tile[F32] !Dev =\n  scalar(scale)'),),

    'gqa-fa-drop-prefix-mask': ((KERNELS,
        'fn gqa_fa_prefix_mask(scores: Tile[F32], k_col: Tile[I32], limit: Tile[I32]) -> Tile[F32] !Dev =\n  select(le_i(k_col, limit), scores, full(tile_shape(scores), f32(-INFINITY)))',
        'fn gqa_fa_prefix_mask(scores: Tile[F32], k_col: Tile[I32], limit: Tile[I32]) -> Tile[F32] !Dev =\n  scores'),),

    'gqa-fa-drop-causal-mask': ((KERNELS,
        'fn gqa_fa_causal_apply(scores: Tile[F32], k_col: Tile[I32], limit: Tile[I32], eff_kv: Tile[I32]) -> Tile[F32] !Dev =\n  select(gqa_fa_causal_pred(k_col, limit), scores, full(tile_shape(scores), f32(-INFINITY)))',
        'fn gqa_fa_causal_apply(scores: Tile[F32], k_col: Tile[I32], limit: Tile[I32], eff_kv: Tile[I32]) -> Tile[F32] !Dev =\n  select(lt_i(k_col, eff_kv), scores, full(tile_shape(scores), f32(-INFINITY)))'),),

    'gqa-fa-causal-strict-lt': ((KERNELS,
        'fn gqa_fa_causal_pred(k_col: Tile[I32], limit: Tile[I32]) -> Tile[Bool] !Dev =\n  le_i(k_col, limit)',
        'fn gqa_fa_causal_pred(k_col: Tile[I32], limit: Tile[I32]) -> Tile[Bool] !Dev =\n  lt_i(k_col, limit)'),),

    'gqa-fa-causal-drop-offset': ((KERNELS,
        'fn gqa_fa_causal_offset(eff_kv: Tile[I32], seq_q: Int) -> Tile[I32] !Dev =\n  sub_i(eff_kv, i_const(seq_q))',
        'fn gqa_fa_causal_offset(eff_kv: Tile[I32], seq_q: Int) -> Tile[I32] !Dev =\n  i_const(0)'),),

    'gqa-fa-causal-early-stop-short': ((KERNELS,
        '  let c_blocks = div_i(add_i(causal_keys, i_const(bk - 1)), i_const(bk))\n  idx_of(min_i(idx_as_tile(total_blocks), c_blocks))',
        '  let c_blocks = div_i(add_i(causal_keys, i_const(bk - 1)), i_const(bk))\n  idx_of(max_i(i_const(1), sub_i(min_i(idx_as_tile(total_blocks), c_blocks), i_const(1))))'),),

    'gqa-fa-drop-online-alpha': ((KERNELS,
        'fn gqa_fa_online_l(l: Tile[F32], alpha: Tile[F32], sum_p: Tile[F32]) -> Tile[F32] !Dev =\n  l * alpha + sum_p',
        'fn gqa_fa_online_l(l: Tile[F32], alpha: Tile[F32], sum_p: Tile[F32]) -> Tile[F32] !Dev =\n  l + sum_p'),),

    'gqa-fa-drop-v-rescale': ((KERNELS,
        'fn gqa_fa_online_acc[D: FloatDtype](p: Tile[F32], dt: Dtype[D], v_tile: Tile[D], acc: Tile[F32], alpha: Tile[F32]) -> Tile[F32] !Dev =\n  mma(p.to(dt), v_tile, acc * alpha)',
        'fn gqa_fa_online_acc[D: FloatDtype](p: Tile[F32], dt: Dtype[D], v_tile: Tile[D], acc: Tile[F32], alpha: Tile[F32]) -> Tile[F32] !Dev =\n  mma(p.to(dt), v_tile, acc)'),),

    'gqa-fa-ignore-kv-len': ((KERNELS,
        'fn gqa_fa_effective_len(kv_len: Param[I32], cap_kv: Int) -> Tile[I32] !Dev =\n  scalar(kv_len)',
        'fn gqa_fa_effective_len(kv_len: Param[I32], cap_kv: Int) -> Tile[I32] !Dev =\n  i_const(cap_kv)'),),

    'gqa-fa-out-roundup': ((KERNELS,
        'fn gqa_fa_out_cells(bhq: Int, seq_q: Int, d: Int, bq: Int) -> Cells =\n  cells([bhq, seq_q, d], [1, bq, d], along = [Axis(2), Axis(0), Axis(1)], squeeze = [0])',
        'fn gqa_fa_out_cells(bhq: Int, seq_q: Int, d: Int, bq: Int) -> Cells =\n  cells([bhq, gqa_fa_ceil_mult(seq_q, bq), d], [1, bq, d], along = [Axis(2), Axis(0), Axis(1)], squeeze = [0])'),),

    'splitkv-bad-kv-start': ((KERNELS,
        'fn split_kv_blk_start(split_id: Tile[I32], blocks_per_split: Tile[I32], total_blocks: Tile[I32]) -> Tile[I32] !Dev =\n  min_i(mul_i(split_id, blocks_per_split), total_blocks)',
        'fn split_kv_blk_start(split_id: Tile[I32], blocks_per_split: Tile[I32], total_blocks: Tile[I32]) -> Tile[I32] !Dev =\n  min_i(i_const(0), total_blocks)'),),

    'splitkv-short-kv-end': ((KERNELS,
        'fn split_kv_blk_end(blk_start: Tile[I32], blocks_per_split: Tile[I32], total_blocks: Tile[I32]) -> Tile[I32] !Dev =\n  min_i(add_i(blk_start, blocks_per_split), total_blocks)',
        'fn split_kv_blk_end(blk_start: Tile[I32], blocks_per_split: Tile[I32], total_blocks: Tile[I32]) -> Tile[I32] !Dev =\n  min_i(add_i(blk_start, blocks_per_split), max_i(i_const(1), sub_i(total_blocks, i_const(1))))'),),

    'splitkv-drop-scale': ((KERNELS,
        'fn split_kv_default_scale(d: Int) -> Float =\n  if d == 64 { 0.125 } else { 0.08838834764831845 }',
        'fn split_kv_default_scale(d: Int) -> Float =\n  if d == 64 { 1.0 } else { 1.0 }'),),

    'splitkv-drop-log2e': ((KERNELS,
        'fn split_kv_log2_scale(eff_scale: Float) -> Tile[F32] !Dev =\n  f_const(F32, f32(eff_scale * 1.4426950408889634))',
        'fn split_kv_log2_scale(eff_scale: Float) -> Tile[F32] !Dev =\n  f_const(F32, f32(eff_scale))'),),

    'splitkv-drop-tail-mask': ((KERNELS,
        'fn split_kv_tail_mask(scores: Tile[F32], k_col: Tile[I32], max_valid_k: Tile[I32]) -> Tile[F32] !Dev =\n  select(le_i(k_col, max_valid_k), scores, full(tile_shape(scores), f32(-INFINITY)))',
        'fn split_kv_tail_mask(scores: Tile[F32], k_col: Tile[I32], max_valid_k: Tile[I32]) -> Tile[F32] !Dev =\n  scores'),),

    'splitkv-ignore-kv-len': ((KERNELS,
        'fn split_kv_effective_len(kv_len: Param[I32], cap_kv: Int) -> Tile[I32] !Dev =\n  scalar(kv_len)',
        'fn split_kv_effective_len(kv_len: Param[I32], cap_kv: Int) -> Tile[I32] !Dev =\n  i_const(cap_kv)'),),

    'splitkv-drop-empty-guard': ((KERNELS,
        'fn split_kv_finalize_o(has_work: Tile[Bool], acc: Tile[F32], l: Tile[F32], bm: Int, d: Int) -> Tile[F32] !Dev = {\n  let safe_l = select(has_work, l, full([bm, 1], f32(1.0)))\n  select(broadcast(has_work, [bm, d]), div(acc, safe_l, approx = true, ftz = true), full([bm, d], f32(0.0)))\n}',
        'fn split_kv_finalize_o(has_work: Tile[Bool], acc: Tile[F32], l: Tile[F32], bm: Int, d: Int) -> Tile[F32] !Dev =\n  div(acc, l, approx = true, ftz = true)'),),

    'splitkv-part-drop-online-alpha': ((KERNELS,
        'fn split_kv_online_acc[D: FloatDtype](p: Tile[F32], dt: Dtype[D], v_tile: Tile[D], acc: Tile[F32], alpha: Tile[F32]) -> Tile[F32] !Dev =\n  mma(p.to(dt), v_tile, acc * alpha)',
        'fn split_kv_online_acc[D: FloatDtype](p: Tile[F32], dt: Dtype[D], v_tile: Tile[D], acc: Tile[F32], alpha: Tile[F32]) -> Tile[F32] !Dev =\n  mma(p.to(dt), v_tile, acc)'),),

    'splitkv-part-wrong-lse': ((KERNELS,
        'fn split_kv_finalize_lse(has_work: Tile[Bool], m: Tile[F32], l: Tile[F32], bm: Int) -> Tile[F32] !Dev = {\n  let safe_l = select(has_work, l, full([bm, 1], f32(1.0)))\n  select(has_work, m + log2(safe_l), full([bm, 1], f32(-INFINITY)))\n}',
        'fn split_kv_finalize_lse(has_work: Tile[Bool], m: Tile[F32], l: Tile[F32], bm: Int) -> Tile[F32] !Dev =\n  select(has_work, m, full([bm, 1], f32(-INFINITY)))'),),

    'splitkv-combine-drop-lse-max': ((KERNELS,
        'fn split_kv_combine_weight(lse_s: Tile[F32], lse_max: Tile[F32]) -> Tile[F32] !Dev =\n  exp2(lse_s - lse_max, ftz = true)',
        'fn split_kv_combine_weight(lse_s: Tile[F32], lse_max: Tile[F32]) -> Tile[F32] !Dev =\n  exp2(lse_s, ftz = true)'),),

    'splitkv-combine-unweighted-avg': ((KERNELS,
        'fn split_kv_combine_step(lse_s: Tile[F32], lse_max: Tile[F32]) -> Tile[F32] !Dev =\n  split_kv_combine_weight(lse_s, lse_max)',
        'fn split_kv_combine_step(lse_s: Tile[F32], lse_max: Tile[F32]) -> Tile[F32] !Dev =\n  select(gt(lse_s, full(tile_shape(lse_s), f32(-INFINITY))), full(tile_shape(lse_s), f32(1.0)), full(tile_shape(lse_s), f32(0.0)))'),),

    'ce-drop-pad-neginf': ((KERNELS,
        'fn ce_in_cells(rows: Int, vocab: Int, bv: Int) -> Cells =\n  cells([rows, vocab], [1, bv], along = [Axis(0), Free], pad = PadNegInf)',
        'fn ce_in_cells(rows: Int, vocab: Int, bv: Int) -> Cells =\n  cells([rows, vocab], [1, bv], along = [Axis(0), Free], pad = PadZero)'),),

    'ce-drop-online-alpha': ((KERNELS,
        'fn ce_online_add(l: Tile[F32], alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  l * alpha + sum_blk',
        'fn ce_online_add(l: Tile[F32], alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  l + sum_blk'),),

    'ce-drop-shift-m': ((KERNELS,
        'fn ce_shift(t: Tile[F32], m: Tile[F32]) -> Tile[F32] !Dev =\n  t - m',
        'fn ce_shift(t: Tile[F32], m: Tile[F32]) -> Tile[F32] !Dev =\n  t'),),

    'ce-drop-target-sub': ((KERNELS,
        'fn ce_nll_value(m: Tile[F32], z_tgt: Tile[F32], log_l: Tile[F32]) -> Tile[F32] !Dev =\n  (m - z_tgt) + log_l',
        'fn ce_nll_value(m: Tile[F32], z_tgt: Tile[F32], log_l: Tile[F32]) -> Tile[F32] !Dev =\n  m + log_l'),),

    'ce-bad-tgt-block': ((KERNELS,
        'fn ce_target_block(tgt: Tile[I32], bv: Int) -> Tile[I32] !Dev =\n  div_i(tgt, i_const(bv))',
        'fn ce_target_block(tgt: Tile[I32], bv: Int) -> Tile[I32] !Dev =\n  i_const(0)'),),

    'ce-drop-tgt-col-mask': ((KERNELS,
        'fn ce_tgt_mask(cols: Tile[I32], tgt: Tile[I32], vocab: Int) -> Tile[Bool] !Dev =\n  eq_i(cols, tgt) & lt_i(cols, i_const(vocab))',
        'fn ce_tgt_mask(cols: Tile[I32], tgt: Tile[I32], vocab: Int) -> Tile[Bool] !Dev =\n  eq_i(cols, tgt)'),),

    'ce-drop-ignore-guard': ((KERNELS,
        'fn ce_is_ignored(tgt: Tile[I32], ign: Tile[I32]) -> Tile[Bool] !Dev =\n  eq_i(tgt, ign)',
        'fn ce_is_ignored(tgt: Tile[I32], ign: Tile[I32]) -> Tile[Bool] !Dev =\n  eq_i(i_const(0), i_const(1))'),),

    'ce-hardcode-ignore-100': ((KERNELS,
        'fn ce_ignore_value(ignore_index: Param[I32]) -> Tile[I32] !Dev =\n  scalar(ignore_index)',
        'fn ce_ignore_value(ignore_index: Param[I32]) -> Tile[I32] !Dev =\n  i_const(-100)'),),

    'ce-lse-wrong-sign': ((KERNELS,
        'fn ce_lse_value(m: Tile[F32], log_l: Tile[F32]) -> Tile[F32] !Dev =\n  m + log_l',
        'fn ce_lse_value(m: Tile[F32], log_l: Tile[F32]) -> Tile[F32] !Dev =\n  m - log_l'),),

    'ce-smooth-drop-tail-mask': ((KERNELS,
        'fn ce_smooth_mask(cols: Tile[I32], vocab: Int) -> Tile[Bool] !Dev =\n  lt_i(cols, i_const(vocab))',
        'fn ce_smooth_mask(cols: Tile[I32], vocab: Int) -> Tile[Bool] !Dev =\n  eq_i(cols, cols)'),),

    'ce-reduce-count-ignored': ((KERNELS,
        'fn ce_reduce_divide(total: Tile[F32], count: Tile[F32], rows: Int) -> Tile[F32] !Dev =\n  total / count',
        'fn ce_reduce_divide(total: Tile[F32], count: Tile[F32], rows: Int) -> Tile[F32] !Dev =\n  total / f_const(F32, f32(to_float(rows)))'),),

    'combiner-capture-check-dropped': ((PROG, 'entry || list.any(inputs, h => not list.contains(visible, h))', 'false && (entry || list.any(inputs, h => not list.contains(visible, h)))'),),
    'combiner-rank-check-dropped': ((PROG, 'list.any(shapes, shape => len(shape) != 0)', 'false && list.any(shapes, shape => len(shape) != 0)'),),
    'combiner-region-check-dropped': ((PROG, 'let reason: Option[String] = if nested {', 'let reason: Option[String] = if false && nested {'),),
    'dynamic-extent-check-dropped': (('std/gpu.dawn', '  for u in uses {',
        '  for u in list.filter(uses, u => u.kind != ExtentI32) {'),),
    'dynamic-suffix-check-dropped': (('std/gpu.dawn', '  for u in uses {',
        '  for u in list.filter(uses, u => u.kind != SuffixI32) {'),),
    'dynamic-metadata-limited-to-i32': (('std/gpu.dawn', '} else { extent[j] }',
        '} else { if extent[j] > 2147483647 { return Err("static metadata narrowed to i32") }\n        extent[j] }'),),

    'idx-check-dropped': (('packages/tileir/src/prog.dawn', '        if not fits_i32(value) {', '        if false {'),),
    'geometry-check-dropped': (('packages/tileir/src/prog.dawn', '  if value < 1 || not fits_i32(value) {', '  if false {'),),
    'pointer-check-dropped': (('packages/tileir/src/prog.dawn', '    if not fits_i32(strides[dim]) {', '    if false {'),),
    'ceil-div-overflows': (('packages/tileir/src/prog.dawn', '(extent[dim] - 1) / tile[dim] + 1', '(extent[dim] + tile[dim] - 1) / tile[dim]'),),
    'suffix-check-dropped': (('packages/tileir/src/prog.dawn', '  if suffix_overflows(suffix, extent) {', '  if false && suffix_overflows(suffix, extent) {'),),
    'suffix-positive-wrap-accepted': (('packages/tileir/src/prog.dawn', '  if suffix_overflows(suffix, extent) {', '  if suffix * extent <= 0 || (false && suffix_overflows(suffix, extent)) {'),),
    'prefix-check-dropped': (('packages/tileir/src/prog.dawn', 'let strides = capacity_strides(name, frames, ops, asking, param, extent)', 'let strides = list.map(range(0, len(extent)), j => list.fold(list.drop(extent, j + 1), 1, (a, b) => a * b))'),),
    'row-major-check-dropped': (('packages/tileir/src/dev.dawn', 'd < 1 || acc < 1 || suffix_overflows(acc, d)', 'd < 1 || acc < 1 || (false && suffix_overflows(acc, d))'),),
    'idx-lower-check-dropped': (('packages/tileir/src/lower.dawn', '    if not fits_i32(value) {', '    if false {'),),
    'pointer-lower-check-dropped': (('packages/tileir/src/lower.dawn', '    if not fits_i32(strides[dim]) {', '    if false {'),),
    'metadata-limited-to-i32': (('packages/tileir/src/lower.dawn', '  CellViewOf(dst, param, dtype, align, shape, strides, dyn_shape, dyn_strides) -> {', '  CellViewOf(dst, param, dtype, align, shape, strides, dyn_shape, dyn_strides) -> {\n    if list.any(strides, s => s > 2147483647) { panic("metadata narrowed to i32") } else { () }'),),
    'metadata-four-bytes': (('packages/tileir/src/bytecode.dawn', 'else { put_le(b, d, 8) }', 'else { put_le(b, d, 4) }'),),
    'e8m0-lower-no-magnitude': ((LOWER, 'ConstInt(d, i32, 0x7fffffff)', 'ConstInt(d, i32, 0xffffffff)'),),
    'e8m0-lower-rne32': ((LOWER, 'if from == "f64" { "ftof_zero" } else { "ftof" }', 'if from == "f64" { "ftof" } else { "ftof" }'),),
    'e8m0-lower-low': ((LOWER, 'ConstInt(d, i32, 0x00400000)', 'ConstInt(d, i32, 0x00800000)'),),
    'e8m0-lower-high': ((LOWER, 'ConstInt(d, i32, 0x7f000000)', 'ConstInt(d, i32, 0x7e800000)'),),
    'e8m0-lower-nan': ((LOWER, 'SelectTile(d, mask, i32, nan, nan_bits, bounded)', 'SelectTile(d, mask, i32, nan, bounded, bounded)'),),
    'read-group-axis': (('packages/tileir/src/prog.dawn', '      let source_axis = axis_number(along[j])', '      let source_axis = if axis_group(along[j]) > 1 { 0 } else { axis_number(along[j]) }'),),
    'read-group-zero': (('packages/tileir/src/prog.dawn', 'BinaryI(d, "divi", "i32", [], ix[j], c)', 'IdxConst(d, 0)'),),
    'read-group-div2': (('packages/tileir/src/prog.dawn', 'IdxConst(c, axis_group(along[j]))', 'IdxConst(c, 2)'),),
    'read-group-shift': (('packages/tileir/src/prog.dawn', 'BinaryI(d, "divi", "i32", [], ix[j], c)', 'BinaryI(d, "shri", "i32", [], ix[j], c)'),),
    'read-n-constant': (('scripts/tile-golden/kernels.dawn', '  let live_keys = idx_of(scalar(n))', '  let _runtime_keys = scalar(n)\n  let live_keys = idx_const(4)'),),
    'read-loop-floor': (('scripts/tile-golden/kernels.dawn', '  for j in d_range(idx_const(0), read_blocks(keys, 1)) {\n    total =', '  let _effective_keys = read_blocks(keys, 1)\n  for j in d_range(idx_const(0), live_keys / idx_const(4)) {\n    total ='),),
    'read-view-capacity': (('packages/tileir/src/prog.dawn', '        ops = ops ++ [CellViewOf(tv, param, dtype, CELL_ALIGN, shape, strides, [limit], []), PartitionViewOf(pv, dtype, tv, tile, range(0, len(tile)), pad)]', '        ops = ops ++ [CellViewOf(tv, param, dtype, CELL_ALIGN, extent, strides, [], []), PartitionViewOf(pv, dtype, tv, tile, range(0, len(tile)), pad)]'),),
    'read-live-stride': (('packages/tileir/src/prog.dawn', '        ops = ops ++ [CellViewOf(tv, param, dtype, CELL_ALIGN, shape, strides, [limit], []), PartitionViewOf(pv, dtype, tv, tile, range(0, len(tile)), pad)]', '        let factor = next\n        let live_stride = next + 1\n        next = mint(name, next, 2)\n        ops = ops ++ [IdxConst(factor, 4), IdxMul(live_stride, limit, factor)]\n        ops = ops ++ [CellViewOf(tv, param, dtype, CELL_ALIGN, shape, [DYN_DIM, 4, 1], [limit], [live_stride]), PartitionViewOf(pv, dtype, tv, tile, range(0, len(tile)), pad)]'),),
    'read-no-mask': (('scripts/tile-golden/kernels.dawn', '    let masked = select(valid, scores, full(tile_shape(scores), math.neg_inf))', '    let _valid = valid\n    let masked = scores'),),
    'read-prefix-cache': (('packages/tileir/src/prog.dawn', '        aims = map.insert(map.insert(aims, tv, param), pv, param)\n        pv', '        aims = map.insert(map.insert(aims, tv, param), pv, param)\n        let cached = match map.get(cell_views, param) { Some(v) -> v, None -> pv }\n        cell_views = map.insert(cell_views, param, cached)\n        cached'),),
    'read-drop-squeeze': (('packages/tileir/src/dev.dawn', '  let ix = t_read_index(position(p), list.map(free, idx_handle))\n  let h: Tile[D] = t_load_view(param_dtype(p), view, ix, [], wire_view(hints))\n  let (storage, squeeze) = t_cell_shape(position(p))\n  if len(squeeze) == 0 { h } else { reshape(h, projected_shape(storage, squeeze)) }', '  let ix = t_read_index(position(p), list.map(free, idx_handle))\n  let h: Tile[D] = t_load_view(param_dtype(p), view, ix, [], wire_view(hints))\n  h'),),

    'entry6-map-unrecognized': (('playground/src/play/tilemap.dawn', 'let arity = list.find([1, 2, 3, 4, 5, 6], k => callee == "trace${k}")', 'let arity = list.find([1, 2, 3, 4, 5], k => callee == "trace${k}")'),),
    'entry6-launch-dropped': (('std/gpu.dawn', 'launch_args(kernel, args, [pair(a), pair(b), pair(c), pair(d), pair(x), pair(y)], grid, geometry, at)', 'launch_args(kernel, args, [pair(a), pair(b), pair(c), pair(d), pair(x)], grid, geometry, at)'),),
    'entry6-launch-duplicated': (('std/gpu.dawn', 'launch_args(kernel, args, [pair(a), pair(b), pair(c), pair(d), pair(x), pair(y)], grid, geometry, at)', 'launch_args(kernel, args, [pair(a), pair(b), pair(c), pair(d), pair(x), pair(x)], grid, geometry, at)'),),
    'entry6-n-constant': (('scripts/tile-golden/kernels.dawn', '  let live = idx_of(scalar(n))', '  let _runtime = scalar(n)\n  let live = idx_const(8)'), ('scripts/tile-golden/kernels.dawn', '  if name == "entry6_dynamic" { entry6_dynamic_check(first) }\n', '    # The dedicated structural mode still checks this recording.\n')),
    'entry6-view-capacity': (('scripts/tile-golden/kernels.dawn', '  let shape = [Fixed(4), Dyn(live)]', '  let _runtime = live\n  let shape = [Fixed(4), Fixed(32)]'), ('scripts/tile-golden/kernels.dawn', '  if name == "entry6_dynamic" { entry6_dynamic_check(first) }\n', '    # The dedicated structural mode still checks this recording.\n')),
    'entry6-loop-floor': (('scripts/tile-golden/kernels.dawn', '  for j in d_range(idx_const(0), index_space_dim(vx, 1)) {', '  for j in d_range(idx_const(0), live / idx_const(8)) {'), ('scripts/tile-golden/kernels.dawn', '  if name == "entry6_dynamic" { entry6_dynamic_check(first) }\n', '    # The dedicated structural mode still checks this recording.\n')),
    'entry6-unmarked': (('packages/tileir/src/prog.dawn', 'pub fn trace6[A, B, C, E, F, G, ^c](name: String, a: Arg[A], b: Arg[B],\n  c: Arg[C], d: Arg[E], e: Arg[F], f: Arg[G],\n  body: fn(Param[A], Param[B], Param[C], Param[E], Param[F], Param[G]) -> Unit !Dev ^{c},\n  hints: ByArch[EntryHints] = [], at: Loc = caller()) -> (TileProg, Entry6[A, B, C, E, F, G]) = {\n  let ctx0 = entry_ctx(name, at)\n  let sigs = [sig_of(a), sig_of(b), sig_of(c), sig_of(d), sig_of(e), sig_of(f)]\n  let args = entry_args(ctx0, sigs)\n  let (prog, geometry) = record_sigs(ctx0, sigs,\n    () => body(param(marker(a), 0), param(marker(b), 1), param(marker(c), 2), param(marker(d), 3),\n      param(marker(e), 4), param(marker(f), 5)), hints)\n  (prog, entry6(name, args[0], args[1], args[2], args[3], args[4], args[5], geometry))\n}\n', 'pub fn trace6[A, B, C, E, F, G, ^c](name: String, a: Arg[A], b: Arg[B],\n  c: Arg[C], d: Arg[E], e: Arg[F], f: Arg[G],\n  body: fn(Param[A], Param[B], Param[C], Param[E], Param[F], Param[G]) -> Unit !Dev ^{c},\n  hints: ByArch[EntryHints] = [], at: Loc = caller()) -> (TileProg, Entry6[A, B, C, E, F, G]) = {\n  let ctx0 = entry_ctx(name, at)\n  let sigs = [sig_of(a), sig_of(b), sig_of(c), sig_of(d), sig_of(e), sig_of(f)]\n  let args = entry_args(ctx0, sigs)\n  let prog = trace_kernel(name, list.map(sigs, kparam_of),\n    () => body(param(marker(a), 0), param(marker(b), 1), param(marker(c), 2), param(marker(d), 3),\n      param(marker(e), 4), param(marker(f), 5)), hints, at = at)\n  (prog, entry6(name, args[0], args[1], args[2], args[3], args[4], args[5], []))\n}\n'),),
    'entry6-sixth-as-pointer': (('packages/tileir/src/prog.dawn', 'let sigs = [sig_of(a), sig_of(b), sig_of(c), sig_of(d), sig_of(e), sig_of(f)]', 'let sigs = [sig_of(a), sig_of(b), sig_of(c), sig_of(d), sig_of(e), Sig { ..sig_of(f), access = Sharing }]'),),
    'entry6-erase-projection': (('packages/tileir/src/prog.dawn', '  let m: Marker = sig_of(a)', '  let s = sig_of(a)\n  let g = match s.g { Grid(e, t, p, along, _sq) -> Grid(e, t, p, along, [])\n    Whole -> Whole }\n  let m: Marker = Sig { ..s, g = g }'),),
    "flash-demo-scale-constant": ((KERNELS,
        "mma(tq, load_at(k, [j]).transpose(), 0.0) * scalar(scale)",
        "mma(tq, load_at(k, [j]).transpose(), 0.0) * 0.255034863948822"),),
    "flash-demo-last-kv": ((KERNELS,
        "for j in d_range(idx_const(0), blocks_of(k, 1)) {",
        "for j in d_range(idx_const(0), blocks_of(k, 1) - idx_const(1)) {"),),
    "gemm-bias-after-convert": ((KERNELS,
        "  max(acc + load_at(bias, [idx_const(0)]), f_const(F32, f32(0.0))).to(BF16)",
        "  max(acc.to(BF16) + load_at(bias, [idx_const(0)]).to(BF16), f_const(F32, f32(0.0)).to(BF16))"),),
    "gemm-relu-before-bias": ((KERNELS,
        "  max(acc + load_at(bias, [idx_const(0)]), f_const(F32, f32(0.0))).to(BF16)",
        "  (max(acc, f_const(F32, f32(0.0))) + load_at(bias, [idx_const(0)])).to(BF16)"),),
    'fa-tail-no-mask': (('scripts/tile-golden/kernels.dawn', '    select(live, s, full(tile_shape(s), math.neg_inf))', '    select(live, s, full(tile_shape(s), math.zero))'),),
    'fa-tail-q-roundup': (('scripts/tile-golden/kernels.dawn', '  let (p, _e) = trace5(name, In(dt, q), In(dt, kv), In(dt, kv), Out(acc_dtype, q), Scalar(acc_dtype),', '  let out = cells([bh, k_blocks(n, c.bq) * c.bq, d], [1, c.bq, d], along = [Axis(2), Axis(0), Axis(1)], squeeze = [0])\n  let (p, _e) = trace5(name, In(dt, q), In(dt, kv), In(dt, kv), Out(acc_dtype, out), Scalar(acc_dtype),'),),
    'fa-tail-extent-short': (('scripts/tile-golden/kernels.dawn', 'i_const(tail_n))', 'i_const(tail_n - 1))'),),
    "mm-tail-k-floor": ((KERNELS,
        "fn k_blocks(k: Int, tk: Int) -> Int = (k + tk - 1) / tk",
        "fn k_blocks(k: Int, tk: Int) -> Int = k / tk"),),
    "mm-tail-no-pad": ((KERNELS,
        '''    let (p, _e) = trace3("matmul_f16",
      In(dt, cells([shape.m, shape.k], [c.tm, c.tk], along = [Axis(0), Free])),
      In(dt, cells([shape.k, shape.n], [c.tk, c.tn], along = [Free, Axis(1)])),''',
        '''    let (p, _e) = trace3("matmul_f16",
      In(dt, cells([shape.m, shape.k], [c.tm, c.tk], pad = NoPadding, along = [Axis(0), Free])),
      In(dt, cells([shape.k, shape.n], [c.tk, c.tn], pad = NoPadding, along = [Free, Axis(1)])),'''),),
    "mm-tail-out-roundup": ((KERNELS,
        "      Out(dt, cells([shape.m, shape.n], [c.tm, c.tn])), mm_f16_kernel(c, shape), hints = hints)",
        "      Out(dt, cells([(shape.m + c.tm - 1) / c.tm * c.tm, (shape.n + c.tn - 1) / c.tn * c.tn], [c.tm, c.tn])), mm_f16_kernel(c, shape), hints = hints)"),),
    "gemm-tail-no-pad": ((KERNELS,
        '''  let (p, _e) = trace4(name,
    In(dt, cells([shape.m, shape.k], [c.tm, c.tk], along = [Axis(0), Free])),
    In(dt, cells([shape.k, shape.n], [c.tk, c.tn], along = [Free, Axis(1)])),
    extra,''',
        '''  let (p, _e) = trace4(name,
    In(dt, cells([shape.m, shape.k], [c.tm, c.tk], pad = NoPadding, along = [Axis(0), Free])),
    In(dt, cells([shape.k, shape.n], [c.tk, c.tn], pad = NoPadding, along = [Free, Axis(1)])),
    extra,'''),),
    "gemm-tail-out-roundup": ((KERNELS,
        "    Out(out, cells([shape.m, shape.n], [c.tm, c.tn])),\n    (a, b, x, o) =>",
        "    Out(out, cells([(shape.m + c.tm - 1) / c.tm * c.tm, (shape.n + c.tn - 1) / c.tn * c.tn], [c.tm, c.tn])),\n    (a, b, x, o) =>"),),
    "gemm-tail-bias-extent-short": ((KERNELS,
        "fn gemm_bias_arg(shape: MmShape, tn: Int) -> Arg[F32] = In(F32, cells([1, shape.n], [1, tn], along = [Free, Axis(1)]))",
        "fn gemm_bias_arg(shape: MmShape, tn: Int) -> Arg[F32] = In(F32, cells([1, shape.n - 1], [1, tn], along = [Free, Axis(1)]))"),),
    "gemm-scale-dropped": ((KERNELS,
        "fn gemm_scale(acc: Tile[F32], alpha: Param[F32]) -> Tile[F32] !Dev = acc * scalar(alpha)",
        "fn gemm_scale(acc: Tile[F32], alpha: Param[F32]) -> Tile[F32] !Dev = acc"),),
    "flash-demo-no-rescale": ((KERNELS,
        "    l = l * alpha + reduce_sum(p, keepdims = true)\n    acc = mma(p.to(dt), load_at(v, [j]), acc * alpha)",
        "    l = l + reduce_sum(p, keepdims = true)\n    acc = mma(p.to(dt), load_at(v, [j]), acc)"),),

    'flash-output-f64': (('scripts/tile-golden/kernels.dawn', 'fn flash_attn[D: FloatDtype, A: FloatDtype + ScalarDtype](q: Param[D], k: Param[D], v: Param[D], o: Param[A], scale: Param[A], dt: Dtype[D], math: FaNumerics[A], tail_n: Int = 0) -> Unit !Dev = {\n', 'fn a2_legacy(q: Param[BF16], k: Param[BF16], v: Param[BF16], o: Param[Float], scale: Param[F32]) -> Unit !Dev = {\n  let tq = load_cell(q)\n  let rows = tile_shape(tq)[0]\n  var m: Tile[F32] = full([rows, 1], f32(-INFINITY))\n  var l: Tile[F32] = full([rows, 1], 0.0)\n  var acc: Tile[F32] = full([rows, tile_shape(tq)[1]], 0.0)\n  for j in d_range(idx_const(0), blocks_of(k, 1)) {\n    let s: Tile[F32] = mma(tq, load_at(k, [j]).transpose(), 0.0) * scalar(scale)\n    let m_new = max(m, reduce_max(s, keepdims = true))\n    let p = exp2(s - m_new, ftz = true)\n    let alpha = exp2(m - m_new, ftz = true)\n    l = l * alpha + reduce_sum(p, keepdims = true)\n    acc = mma(p.to(BF16), load_at(v, [j]), acc * alpha)\n    m = m_new\n  }\n  store_cell(o, div(acc, l, approx = true, ftz = true).to(F64))\n}\n\nfn a2_record(arch: Arch, d: Int, n: Int, bh: Int, plan: FaPlan) -> TileProg = {\n  let c = plan.tiles\n  recording_policy(arch, c.bq, plan.hints)\n  let q = cells([bh, n, d], [1, c.bq, d], along = [Axis(2), Axis(0), Axis(1)], squeeze = [0])\n  let kv = cells([bh, n, d], [1, c.bk, d], along = [Axis(2), Free, Axis(1)], squeeze = [0])\n  let (p, _e) = trace5("flash_attn_bf16", In(BF16, q), In(BF16, kv), In(BF16, kv), Out(F64, q), Scalar(F32),\n    a2_legacy, hints = plan.hints)\n  p\n}\n\nfn flash_attn[D: FloatDtype, A: FloatDtype + ScalarDtype](q: Param[D], k: Param[D], v: Param[D], o: Param[A], scale: Param[A], dt: Dtype[D], math: FaNumerics[A], tail_n: Int = 0) -> Unit !Dev = {\n'), ('scripts/tile-golden/kernels.dawn', '    fa_record_typed("flash_attn_bf16", arch, BF16, F32, fa_bf16_math(), c, d, n, bh, at = at)', '    a2_record(arch, d, n, bh, c)'), ('scripts/tile-golden/kernels.dawn', '  "flash_attn_bf16" -> {\n    let (p, _e) = trace5("flash_attn_bf16",\n      In(BF16, cells([1, ATT_M, ATT_D], [1, 64, ATT_D], along = [Axis(2), Axis(0), Axis(1)], squeeze = [0])),\n      In(BF16, cells([1, ATT_N, ATT_D], [1, 64, ATT_D], along = [Axis(2), Free, Axis(1)], squeeze = [0])),\n      In(BF16, cells([1, ATT_N, ATT_D], [1, 64, ATT_D], along = [Axis(2), Free, Axis(1)], squeeze = [0])),\n      Out(F32, cells([1, ATT_M, ATT_D], [1, 64, ATT_D], along = [Axis(2), Axis(0), Axis(1)], squeeze = [0])), Scalar(F32), fa_kernel(BF16, fa_bf16_math()))\n    p\n  }\n', '  "flash_attn_bf16" -> a2_record(Generic, ATT_D, ATT_N, 1, fa_plan(BF16, Generic, ATT_D))\n')),
    'flash-output-one-f64': (('scripts/tile-golden/kernels.dawn', 'fn flash_attn[D: FloatDtype, A: FloatDtype + ScalarDtype](q: Param[D], k: Param[D], v: Param[D], o: Param[A], scale: Param[A], dt: Dtype[D], math: FaNumerics[A], tail_n: Int = 0) -> Unit !Dev = {\n', 'fn a2_legacy(q: Param[BF16], k: Param[BF16], v: Param[BF16], o: Param[Float], scale: Param[F32]) -> Unit !Dev = {\n  let tq = load_cell(q)\n  let rows = tile_shape(tq)[0]\n  var m: Tile[F32] = full([rows, 1], f32(-INFINITY))\n  var l: Tile[F32] = full([rows, 1], 0.0)\n  var acc: Tile[F32] = full([rows, tile_shape(tq)[1]], 0.0)\n  for j in d_range(idx_const(0), blocks_of(k, 1)) {\n    let s: Tile[F32] = mma(tq, load_at(k, [j]).transpose(), 0.0) * scalar(scale)\n    let m_new = max(m, reduce_max(s, keepdims = true))\n    let p = exp2(s - m_new, ftz = true)\n    let alpha = exp2(m - m_new, ftz = true)\n    l = l * alpha + reduce_sum(p, keepdims = true)\n    acc = mma(p.to(BF16), load_at(v, [j]), acc * alpha)\n    m = m_new\n  }\n  store_cell(o, div(acc, l, approx = true, ftz = true).to(F64))\n}\n\nfn a2_record(arch: Arch, d: Int, n: Int, bh: Int, plan: FaPlan) -> TileProg = {\n  let c = plan.tiles\n  recording_policy(arch, c.bq, plan.hints)\n  let q = cells([bh, n, d], [1, c.bq, d], along = [Axis(2), Axis(0), Axis(1)], squeeze = [0])\n  let kv = cells([bh, n, d], [1, c.bk, d], along = [Axis(2), Free, Axis(1)], squeeze = [0])\n  let (p, _e) = trace5("flash_attn_bf16", In(BF16, q), In(BF16, kv), In(BF16, kv), Out(F64, q), Scalar(F32),\n    a2_legacy, hints = plan.hints)\n  p\n}\n\nfn flash_attn[D: FloatDtype, A: FloatDtype + ScalarDtype](q: Param[D], k: Param[D], v: Param[D], o: Param[A], scale: Param[A], dt: Dtype[D], math: FaNumerics[A], tail_n: Int = 0) -> Unit !Dev = {\n'), ('scripts/tile-golden/kernels.dawn', '  "flash_bf16_sm90_d128" -> fa_named("flash_bf16_sm90_d128", Sm90, 128)', '  "flash_bf16_sm90_d128" -> TileProg { ..a2_record(Sm90, 128, 256, 1, fa_plan(BF16, Sm90, 128)), name = "flash_bf16_sm90_d128" }')),
    'flash-output-bf16': (('scripts/tile-golden/kernels.dawn', 'FloatDtype, wire_entry,', 'FloatDtype, float_dtype, wire_entry,'), ('scripts/tile-golden/kernels.dawn', 'div(x, y, approx = true, ftz = math.div_ftz)', 'div(x, y, approx = true, ftz = math.div_ftz).to(BF16).to(float_dtype())')),

    'flash-exp-swapped': (('scripts/tile-golden/kernels.dawn', '  if math.base2 { exp2(x, ftz = math.exp_ftz) } else { exp(x) }', '  if not math.base2 { exp2(x, ftz = math.exp_ftz) } else { exp(x) }'),),
    'flash-exp-ftz-dropped': (('scripts/tile-golden/kernels.dawn', '    let p = fa_exp(math, scores - m_new)', '    let p = if math.base2 { exp2(scores - m_new, ftz = false) } else { exp(scores - m_new) }'),),
    'flash-div-exact': (('scripts/tile-golden/kernels.dawn', 'div(x, y, approx = true, ftz = math.div_ftz)', 'div(x, y, approx = false, ftz = false)'),),
    'flash-div-ftz-dropped': (('scripts/tile-golden/kernels.dawn', 'div(x, y, approx = true, ftz = math.div_ftz)', 'div(x, y, approx = true, ftz = false)'),),
    'flash-l-rounded': (('scripts/tile-golden/kernels.dawn', 'FloatDtype, wire_entry,', 'FloatDtype, float_dtype, wire_entry,'), ('scripts/tile-golden/kernels.dawn', 'l = l * alpha + reduce_sum(p, keepdims = true)', 'l = l * alpha + reduce_sum(p.to(dt).to(float_dtype()), keepdims = true)')),
    'flash-p-unrounded': (('scripts/tile-golden/kernels.dawn', 'FloatDtype, wire_entry,', 'FloatDtype, float_dtype, wire_entry,'), ('scripts/tile-golden/kernels.dawn', '    acc = mma(p.to(dt), load_at(v, [j]), acc * alpha)', '    acc = mma(p, load_at(v, [j]).to(float_dtype()), acc * alpha)')),

    "staged-token-unmerged": ((
        PROG,
        '            tok = if ordered { base + data_count } else { entry_tok }',
        '            tok = entry_tok',
    ),),
    "staged-token-join": ((
        PROG,
        '            ops = outer ++ [If(all_results, cond, true_body, false_body)]',
        '            ops = outer ++ [If(results, cond, on_true, ops ++ [Yield(yields)])]\n            if ordered { ops = ops ++ [JoinToks(base + data_count, [then_tok, tok])] }',
    ),),
    "staged-fork-accepted": ((
        PROG,
        '  If(_results, _cond, on_true, on_false) -> writes_in(defs, on_true) ++ writes_in(defs, on_false)',
        '  If(_results, _cond, _on_true, _on_false) -> []',
    ),),
    "staged-write-leaks": ((
        KERNELS,
        '  if staged_choice(a) { store(o, base, load_cell(a) + 11.0) }',
        '  store(o, base, load_cell(a) + 11.0)\n  if staged_choice(a) { store(o, base, load_cell(a) + 11.0) }',
    ),),
    "staged-rank-accepted": ((
        PROG,
        '        check_rank0(name, frames, ops, held, writer(marks, calls, "if"), "condition", cond, "i1")',
        '        ()',
    ),),
    "staged-dtype-accepted": ((
        PROG,
        '            check_same_rows(name, frames, ops, held, writer(marks, calls, "if"), "yield", then_yields(on_true), yields)',
        '            ()',
    ),),
    "staged-one-arm-accepted": ((
        DEV,
        '  t_result_reset(rs)',
        '  ()',
    ),),
    "staged-eager-arm": ((
        DEV,
        '  let before = carry_gets(cs)\n  t_if_begin(c)',
        '  let before = carry_gets(cs)\n  on_true()\n  t_if_begin(c)',
    ),),
    "staged-invariance": ((
        KERNELS,
        '  if idx_eq(b, idx_const(0)) { () } else { answer = hi.get() - lo.get() }',
        '  if idx_eq(b, idx_const(1)) { () } else { answer = hi.get() - lo.get() }',
    ),),

    "shift-count-unmasked": ((
        DEV,
        '  let count = t_binaryi("andi", dt, shape_of(y), y, limit)',
        '  let count = y',
    ),),
    "shift-witness-mismatch": ((
        DEV,
        '  let dt = dtype_name(d)\n  let mask = match dt',
        '  let dt = if dtype_name(d) == "i32" { "i16" } else { dtype_name(d) }\n  let mask = match dt',
    ),),
    "mask-and-as-andi": ((
        DEV,
        'dt == "i1" && (op == "andi" || op == "ori")',
        'dt == "i1" && op == "ori"',
    ),),
    "bits-witness-mismatch": ((
        DEV,
        'let dt = dtype_name(d)\n  let x: Int = a\n  let y: Int = b',
        'let dt = if dtype_name(d) == "i32" { "i16" } else { dtype_name(d) }\n  let x: Int = a\n  let y: Int = b',
    ),),
    "drop-store-token": ((
        RENDER,
        ' token=${name(tok_in)}${hints_attr(hints)} : ${ty(ptr_ty)}, ${ty(val_ty)}${opt_ty(mask, mask_ty)} -> token',
        '${hints_attr(hints)} : ${ty(ptr_ty)}, ${ty(val_ty)}${opt_ty(mask, mask_ty)} -> token',
    ),),
    "load-dtype-f64": ((
        DEV,
        't_load(position(p), param_dtype(p), i, shape, strides_or_row_major(shape, strides, at),',
        't_load(position(p), "f64", i, shape, strides_or_row_major(shape, strides, at),',
    ),),
    "make-token-as-iota": ((
        BYTECODE,
        'const OP_MAKE_TOKEN: Int = 0x44',
        'const OP_MAKE_TOKEN: Int = 0x3A',
    ),),
    "store-token-unwritten": ((
        BYTECODE,
        'emit_ref(emit_opt_ref(emit_ref(emit_ref(w1, ptrs), value), mask), tok_in)',
        'emit_opt_ref(emit_ref(emit_ref(w1, ptrs), value), mask)',
    ),),
    "f64-tag-as-i64": ((
        BYTECODE,
        '  "f64" -> 9',
        '  "f64" -> 4',
    ),),
    "loop-token-not-carried": ((
        PROG,
        ('            tok = if drop { last(inits) } else { last(results) }\n'),
        ('            ()\n'),
    ),),
    "region-stack-pop": ((
        PROG,
        'let (outer, inner) = (saved, ops)',
        'let (outer, inner) = (ops, saved)',
    ),),
    "for-results-not-rolled-back": ((
        BYTECODE,
        'fn roll_back(before: W, after: W) -> W = W { ..after, index = before.index, nvals = before.nvals }',
        'fn roll_back(before: W, after: W) -> W = after',
    ),),
    "addf-no-rounding": ((
        RENDER,
        '  "addf" | "subf" | "mulf" | "divf" | "addf_ftz" | "mulf_ftz" -> " rounding<nearest_even>"',
        '  "addf" | "subf" | "mulf" | "divf" | "addf_ftz" | "mulf_ftz" -> ""',
    ),),
    "bf16-tag-as-i16": ((
        BYTECODE,
        '  "bf16" -> 6',
        '  "bf16" -> 2',
    ),),
    "load-pad-flag-as-token": ((
        BYTECODE,
        'const LOAD_FLAG_PAD: Int = 8',
        'const LOAD_FLAG_PAD: Int = 16',
    ),),
    "ftoi-rounds-instead-of-truncates": ((
        BYTECODE,
        '  "ftoi" -> [SIGNED, ROUND_INT_TO_ZERO]',
        '  "ftoi" -> [SIGNED, ROUND_NEAREST_EVEN]',
    ),),
    "scan-result-drops-the-dim": ((
        BYTECODE,
        ('    let w1 = emit(emit(w0, OP_SCAN), len(tys))\n'
         '    let w2 = list.fold(tys, w1, (w, t) => {'),
        ('    let w1 = emit(emit(w0, OP_SCAN), len(tys))\n'
         '    let w2 = list.fold(list.map(tys, rank0_of), w1, (w, t) => {'),
    ),),
    "atomic-rmw-claims-weak-ordering": ((
        BYTECODE,
        '  _ -> (mode, ORDER_RELAXED, SCOPE_DEVICE)',
        '  _ -> (mode, ORDER_WEAK, SCOPE_DEVICE)',
    ),),
    "atomic-cas-writes-an-rmw-mode": ((
        BYTECODE,
        ('    let w3 = emit(emit(emit(emit(w2, tok), flags), ORDER_RELAXED), SCOPE_DEVICE)\n'
         '    emit_ref(emit_opt_ref(emit_ref(emit_ref(emit_ref(w3, ptrs), cmp), val), mask), tok_in)'),
        ('    let w3 = emit(emit(emit(emit(emit(w2, tok), flags), ORDER_RELAXED), SCOPE_DEVICE), rmw_mode_value("add"))\n'
         '    emit_ref(emit_opt_ref(emit_ref(emit_ref(emit_ref(w3, ptrs), cmp), val), mask), tok_in)'),
    ),),
    "trig-extra-flags": ((
        BYTECODE,
        '    "sin", "cos", "tan", "sinh", "cosh", "atan2", "remf"]))',
        '    "cos", "tan", "sinh", "cosh", "atan2", "remf"]))',
    ),),
    "join-tokens-operand-count-wrong": ((
        BYTECODE,
        'let w1 = emit(emit_op_counted(w0, OP_JOIN_TOKENS, Token), len(toks))',
        'let w1 = emit(emit_op_counted(w0, OP_JOIN_TOKENS, Token), len(toks) + 1)',
    ),),
    "cat-dim-swapped": ((
        BYTECODE,
        'emit_ref(emit_ref(emit(emit_op(w0, OP_CAT, to), dim), lhs), rhs)',
        'emit_ref(emit_ref(emit(emit_op(w0, OP_CAT, to), 1 - dim), lhs), rhs)',
    ),),
    "int-to-ptr-as-ptr-to-int": ((
        BYTECODE,
        'IntToPtrTile(_dst, src, _from, to) -> emit_ref(emit_op(w0, OP_INT_TO_PTR, to), src)',
        'IntToPtrTile(_dst, src, _from, to) -> emit_ref(emit_op(w0, OP_PTR_TO_INT, to), src)',
    ),),
    "ptr-to-int-as-int-to-ptr": ((
        BYTECODE,
        'PtrToIntTile(_dst, src, _from, to) -> emit_ref(emit_op(w0, OP_PTR_TO_INT, to), src)',
        'PtrToIntTile(_dst, src, _from, to) -> emit_ref(emit_op(w0, OP_INT_TO_PTR, to), src)',
    ),),
    "ptr-to-ptr-as-bitcast": ((
        BYTECODE,
        'PtrToPtrTile(_dst, src, _from, to) -> emit_ref(emit_op(w0, OP_PTR_TO_PTR, to), src)',
        'PtrToPtrTile(_dst, src, _from, to) -> emit_ref(emit_op(w0, OP_BITCAST, to), src)',
    ),),
    "i16-tag-as-bf16": ((
        BYTECODE,
        ('  "i16" -> 2\n'),
        ('  "i16" -> 6\n'),
    ),),
    "i64-payload-four-bytes": ((
        BYTECODE,
        '  "i64" -> bytes.freeze(put_le(bytes.buf(), value, 8))',
        '  "i64" -> bytes.freeze(put_le(bytes.buf(), value, 4))',
    ),),
    "i32-tag-as-f32": ((
        BYTECODE,
        '  "i32" -> 3',
        '  "i32" -> 7',
    ),),
    "i32-payload-two-bytes": ((
        BYTECODE,
        '  "i32" -> bytes.freeze(put_le(bytes.buf(), value, 4))',
        '  "i32" -> bytes.freeze(put_le(bytes.buf(), value, 2))',
    ),),
    "f32-tag-as-tf32": ((
        BYTECODE,
        '  "f32" -> 7',
        '  "f32" -> 8',
    ),),
    "f32-payload-two-bytes": ((
        BYTECODE,
        '  "f32" -> bytes.freeze(put_le(bytes.buf(), ieee_bits(narrow.round_f32(value), 24, -126, 127), 4))',
        '  "f32" -> bytes.freeze(put_le(bytes.buf(), ieee_bits(narrow.round_f32(value), 24, -126, 127), 2))',
    ),),
    "f16-tag-as-i16": ((
        BYTECODE,
        '  "f16" -> 5',
        '  "f16" -> 2',
    ),),
    "f16-payload-one-byte": ((
        BYTECODE,
        '  "f16" -> bytes.freeze(put_le(bytes.buf(), narrow.f16_bits(narrow.round_f16(value)), 2))',
        '  "f16" -> bytes.freeze(put_le(bytes.buf(), narrow.f16_bits(narrow.round_f16(value)), 1))',
    ),),
    "i1-tag-as-i8": ((
        BYTECODE,
        '  "i1" -> 0',
        '  "i1" -> 1',
    ),),
    "i1-payload-three-bytes": ((
        BYTECODE,
        'bytes.freeze(list.fold(range(0, (n + 7) / 8), bytes.buf(), (b, _k) => bytes.put(b, byte)))',
        'bytes.freeze(list.fold(range(0, 3), bytes.buf(), (b, _k) => bytes.put(b, byte)))',
    ),),
    "e4m3-tag-as-i8": ((
        BYTECODE,
        ('  "f8E4M3FN" -> 10\n'),
        ('  "f8E4M3FN" -> 1\n'),
    ),),
    "e8m0-rounding-as-nearest-even": ((
        BYTECODE,
        '  if to == "f8E8M0FNU" { ROUND_ZERO } else { ROUND_NEAREST_EVEN }',
        '  ROUND_NEAREST_EVEN',
    ),),
    "e8m0-tag-as-f8e5m2": ((
        BYTECODE,
        ('  "f8E8M0FNU" -> 18\n'),
        ('  "f8E8M0FNU" -> 11\n'),
    ),),
    "loop-carried-not-rolled-back": ((
        BYTECODE,
        '    roll_back(w_block, w_body)',
        '    w_body',
    ),),
    "break-values-missing": ((
        BYTECODE,
        '  BreakVals(values, _tys) -> list.fold(values, emit(emit(emit(w0, OP_BREAK), 0), len(values)), emit_ref)',
        '  BreakVals(_values, _tys) -> emit(emit(emit(w0, OP_BREAK), 0), 0)',
    ),),
    "overflow-attr-not-written": ((
        BYTECODE,
        ('  "addi_nsw" -> [OVERFLOW_NSW]\n'
         '  "subi_nuw" -> [OVERFLOW_NUW]\n'
         '  "muli_nw" -> [OVERFLOW_NW]'),
        ('  "addi_nsw" -> []\n'
         '  "subi_nuw" -> []\n'
         '  "muli_nw" -> []'),
    ),),
    "atomic-memory-attrs-swapped": ((
        BYTECODE,
        ('  "add_acquire_tl_blk" -> ("add", ORDER_ACQUIRE, SCOPE_TL_BLK)\n'
         '  "add_release_sys" -> ("add", ORDER_RELEASE, SCOPE_SYS)\n'
         '  "add_acq_rel_device" -> ("add", ORDER_ACQ_REL, SCOPE_DEVICE)'),
        ('  "add_acquire_tl_blk" -> ("add", SCOPE_TL_BLK, ORDER_ACQUIRE)\n'
         '  "add_release_sys" -> ("add", SCOPE_SYS, ORDER_RELEASE)\n'
         '  "add_acq_rel_device" -> ("add", SCOPE_DEVICE, ORDER_ACQ_REL)'),
    ),),
    "rmw-addf-as-add": ((
        BYTECODE,
        '  "addf" -> 4',
        '  "addf" -> 3',
    ),),
    "assert-message-tagged": ((
        BYTECODE,
        '    emit_ref(emit(emit(w1, OP_ASSERT), si), cond)',
        '    emit_ref(emit(emit(emit(w1, OP_ASSERT), 5), si), cond)',
    ),),
    "print-tko-token-unwritten": ((
        BYTECODE,
        '    emit_ref(list.fold(args, emit(emit(w2, si), len(args)), emit_ref), tok_in)',
        '    list.fold(args, emit(emit(w2, si), len(args)), emit_ref)',
    ),),
    "assume-divby-tag-as-same-elements": ((
        BYTECODE,
        'const ATTR_DIV_BY: Int = 8',
        'const ATTR_DIV_BY: Int = 9',
    ),),
    "assume-same-elements-payload-four-bytes": ((
        BYTECODE,
        '  W { ..w, body = list.fold(xs, put_varint(w.body, len(xs)), (b, x) => put_le(b, x, 8)) }',
        '  W { ..w, body = list.fold(xs, put_varint(w.body, len(xs)), (b, x) => put_le(b, x, 4)) }',
    ),),
    "assume-bounded-bounds-swapped": ((
        BYTECODE,
        '    emit_opt_signed(emit_opt_signed(w1, lb), ub)',
        '    emit_opt_signed(emit_opt_signed(w1, ub), lb)',
    ),),
    "global-record-alignment-dropped": ((
        BYTECODE,
        '    let b4 = put_varint(put_varint(put_varint(put_varint(b, si), ti), ci), g.align)',
        '    let b4 = put_varint(put_varint(put_varint(b, si), ti), ci)',
    ),),
    "global-visibility-omitted-at-13-3": ((
        BYTECODE,
        '      put_varint(put_varint(b4, if g.is_private { VIS_PRIVATE } else { VIS_PUBLIC }), if g.constant { 1 } else { 0 })',
        '      b4',
    ),),
    "get-global-symbol-not-written": ((
        BYTECODE,
        ('    let (w2, si) = str_of(w1, sym)\n'
         '    emit(w2, si)'),
        ('    let (w2, _si) = str_of(w1, sym)\n'
         '    w2'),
    ),),
    "visibility-private-written-as-public": ((
        BYTECODE,
        'put_varint(put_varint(b4, if g.is_private { VIS_PRIVATE } else { VIS_PUBLIC }), if g.constant { 1 } else { 0 })',
        'put_varint(put_varint(b4, VIS_PUBLIC), if g.constant { 1 } else { 0 })',
    ),),
    "constant-flag-as-mutable": ((
        BYTECODE,
        'put_varint(put_varint(b4, if g.is_private { VIS_PRIVATE } else { VIS_PUBLIC }), if g.constant { 1 } else { 0 })',
        'put_varint(put_varint(b4, if g.is_private { VIS_PRIVATE } else { VIS_PUBLIC }), 0)',
    ),),
    "hint-dictionary-count-wrong": ((
        BYTECODE,
        'ATTR_DICTIONARY), len(under))',
        'ATTR_DICTIONARY), len(under) + 1)',
    ),),
    "hint-tag-as-dictionary": ((
        BYTECODE,
        'const ATTR_OPTIMIZATION_HINTS: Int = 11',
        'const ATTR_OPTIMIZATION_HINTS: Int = 10',
    ),),
    "hint-flag-bit-misplaced": ((
        BYTECODE,
        'const LOAD_FLAG_HINTS: Int = 2',
        'const LOAD_FLAG_HINTS: Int = 1',
    ),),
    "hint-entry-flag-dropped": ((
        BYTECODE,
        'const FLAG_HAS_HINTS: Int = 0x04',
        'const FLAG_HAS_HINTS: Int = 0x00',
    ),),
    "hint-view-flag-bit-misplaced": ((
        BYTECODE,
        'const VIEW_FLAG_HINTS: Int = 2',
        'const VIEW_FLAG_HINTS: Int = 1',
    ),),
    "hint-view-after-inbounds": ((
        BYTECODE,
        '    let w4 = emit(emit_ref(inbounds(emit_hints(w3, hints), flags), view), len(indices))',
        '    let w4 = emit(emit_ref(emit_hints(inbounds(w3, flags), hints), view), len(indices))',
    ),),
    "hint-view-store-flag-dropped": ((
        BYTECODE,
        'OP_STORE_VIEW_TKO), 1), tk), hints_flag(hints, VIEW_FLAG_HINTS) | VIEW_FLAG_TOKEN)',
        'OP_STORE_VIEW_TKO), 1), tk), VIEW_FLAG_TOKEN)',
    ),),
    "exp-rounding-unwritten": ((
        BYTECODE,
        ('  } else if op == "exp" && exp_has_rounding() {\n'
         '    Some(ROUND_FULL)'),
        ('  } else if op == "exp" && false {\n'
         '    Some(ROUND_FULL)'),
    ),),
    "mmaf-flags-unwritten": ((
        BYTECODE,
        '    let w2 = if mmaf_has_flags() { emit(w1, MMAF_FLAG_FAST_ACC_UNSET) } else { w1 }',
        '    let w2 = w1',
    ),),
    "header-minor-still-2": ((
        BYTECODE,
        'bytes.put(bytes.put(magic(), BYTECODE_MAJOR), BYTECODE_MINOR)',
        'bytes.put(bytes.put(magic(), BYTECODE_MAJOR), 2)',
    ),),
    "alloca-flags-unwritten": ((
        BYTECODE,
        '    let w1 = emit(emit_op(w0, OP_ALLOCA, t), if shared { ALLOCA_FLAG_GLOBAL } else { 0 })',
        '    let w1 = emit_op(w0, OP_ALLOCA, t)',
    ),),
    "alloca-alignment-as-num-elem": ((
        BYTECODE,
        '    emit(emit(w1, num_elem), align)',
        '    emit(emit(w1, num_elem), num_elem)',
    ),),
    "mmaf-scaled-scale-operand-missing": ((
        BYTECODE,
        '    emit_ref(emit_ref(emit_ref(emit_ref(emit_ref(w1, lhs), rhs), acc), lhs_scale), rhs_scale)',
        '    emit_ref(emit_ref(emit_ref(emit_ref(w1, lhs), rhs), acc), lhs_scale)',
    ),),
    "mmaf-scaled-writes-a-flags-word": ((
        BYTECODE,
        '    let w1 = emit_op(w0, OP_MMAF_SCALED, t)',
        '    let w1 = emit(emit_op(w0, OP_MMAF_SCALED, t), 0)',
    ),),
    "i4-tag-as-i8": ((
        BYTECODE,
        '  "i4" -> 22',
        '  "i4" -> 1',
    ),),
    "e2m1-tag-as-i4": ((
        BYTECODE,
        '  "f4E2M1FN" -> 19',
        '  "f4E2M1FN" -> 22',
    ),),
    "unpack-as-pack": ((
        BYTECODE,
        'const OP_UNPACK: Int = 0x70',
        'const OP_UNPACK: Int = 0x6F',
    ),),
    "pack-result-shape-unhalved": ((
        PROG,
        '  [bits / dtype_bits(to)]',
        '  [lanes_of(shape)]',
    ),),
    "tensor-view-tag-as-ptr": ((
        BYTECODE,
        'bytes.put(bytes.buf(), TAG_TENSOR_VIEW)), ei)',
        'bytes.put(bytes.buf(), TAG_PTR)), ei)',
    ),),
    "partition-view-padding-inline-flag-at-13-3": ((
        BYTECODE,
        'fn partition_view_has_bitfield() -> Bool = at_least(13, 3)',
        'fn partition_view_has_bitfield() -> Bool = false',
    ),),
    "padding-nan-on-integer-elements": ((
        BYTECODE,
        '  PadZero -> Some(PAD_ZERO)',
        '  PadZero -> Some(PAD_NAN)',
    ),),
    "dynamic-dim-written-static": ((
        BYTECODE,
        'if d == DYN_DIM { bytes.put(put_le(b, 0, 7), 0x80) } else { put_le(b, d, 8) }',
        'if d == DYN_DIM { put_le(b, 4096, 8) } else { put_le(b, d, 8) }',
    ),),
    "tensor-shape-as-index-space-shape": ((
        BYTECODE,
        'emit_shape_query(w0, OP_GET_TENSOR_SHAPE, len(dsts), res_ty, src)',
        'emit_shape_query(w0, OP_GET_INDEX_SPACE_SHAPE, len(dsts), res_ty, src)',
    ),),
    "index-space-shape-as-tensor-shape": ((
        BYTECODE,
        'emit_shape_query(w0, OP_GET_INDEX_SPACE_SHAPE, len(dsts), res_ty, src)',
        'emit_shape_query(w0, OP_GET_TENSOR_SHAPE, len(dsts), res_ty, src)',
    ),),
    "make-strided-view-as-partition-view": ((
        BYTECODE,
        'emit_ref(emit_op(w0, OP_MAKE_STRIDED_VIEW, t), src)',
        'emit_ref(emit_op(w0, OP_MAKE_PARTITION_VIEW, t), src)',
    ),),
    "make-gather-view-as-strided-view": ((
        BYTECODE,
        'emit_ref(emit_op(w0, OP_MAKE_GATHER_SCATTER_VIEW, t), src)',
        'emit_ref(emit_op(w0, OP_MAKE_STRIDED_VIEW, t), src)',
    ),),
    "gather-sparse-dim-and-tensor-view-swapped": ((
        BYTECODE,
        'let b2 = put_varint(put_varint(b1, tvi), sparse_dim)',
        'let b2 = put_varint(put_varint(b1, sparse_dim), tvi)',
    ),),
    "atomic-red-scope-and-mode-swapped": ((
        BYTECODE,
        'emit(emit(emit(w2, ORDER_RELAXED), scope_value(scope)), red_mode_value(mode))',
        'emit(emit(emit(w2, ORDER_RELAXED), red_mode_value(mode)), scope_value(scope))',
    ),),
    "atomic-red-value-and-token-swapped": ((
        BYTECODE,
        'emit_ref(emit_ref(list.fold(indices, w4, emit_ref), value), tok_in)',
        'emit_ref(emit_ref(list.fold(indices, w4, emit_ref), tok_in), value)',
    ),),
    "ptr-flags-unwritten": ((
        BYTECODE,
        'fn ptr_param_bits(b: bytes.Buf) -> bytes.Buf = if ptr_has_flags() { put_varint(b, 0) } else { b }',
        'fn ptr_param_bits(b: bytes.Buf) -> bytes.Buf = b',
    ),),
    "ftoi-flags-unwritten": ((
        BYTECODE,
        'fn ftoi_flags(op: String, w: W) -> W = if (op == "ftoi" || op == "ftoi_sat") && ftoi_has_flags() { emit(w, ftoi_flag_word(op)) } else { w }',
        'fn ftoi_flags(op: String, w: W) -> W = w',
    ),),
    "view-inbounds-unwritten": ((
        BYTECODE,
        '    list.fold(flags, emit(w, len(flags)), (v, b) => emit_byte(v, if b { 1 } else { 0 }))',
        '    w',
    ),),
    "view-inbounds-all-true": ((
        BYTECODE,
        '(v, b) => emit_byte(v, if b { 1 } else { 0 })',
        '(v, _b) => emit_byte(v, 1)',
    ),),
    "view-inbounds-promise-dropped": ((
        BYTECODE,
        '(v, b) => emit_byte(v, if b { 1 } else { 0 })',
        '(v, _b) => emit_byte(v, 0)',
    ),),
    "header-minor-still-3": ((
        BYTECODE,
        'bytes.put(bytes.put(magic(), BYTECODE_MAJOR), BYTECODE_MINOR)',
        'bytes.put(bytes.put(magic(), BYTECODE_MAJOR), 3)',
    ),),
    "fpowi-exponent-as-float": ((
        BYTECODE,
        'emit_ref(emit_ref(emit_op(w0, OP_FPOWI, t), base), exp)',
        'emit_ref(emit_ref(emit_op(w0, OP_FPOWI, t), base), base)',
    ),),
    "fpowi-as-fpowf": ((
        BYTECODE,
        'emit_ref(emit_ref(emit_op(w0, OP_FPOWI, t), base), exp)',
        'emit_ref(emit_ref(emit_op(w0, OP_FPOWF, t), base), exp)',
    ),),
    "insert-source-and-destination-swapped": ((
        BYTECODE,
        'list.fold(indices, emit_ref(emit_ref(w1, src), dest), emit_ref)',
        'list.fold(indices, emit_ref(emit_ref(w1, dest), src), emit_ref)',
    ),),
    "insert-index-dropped": ((
        BYTECODE,
        ('    let w1 = emit(emit_op_counted(w0, OP_INSERT, to), 2 + len(indices))\n'
         '    list.fold(indices, emit_ref(emit_ref(w1, src), dest), emit_ref)'),
        ('    let w1 = emit(emit_op_counted(w0, OP_INSERT, to), 1 + len(indices))\n'
         '    list.fold(list.drop(indices, 1), emit_ref(emit_ref(w1, src), dest), emit_ref)'),
    ),),
    "loop-return-as-break": ((
        BYTECODE,
        '  Ret -> emit(emit(emit(w0, OP_RETURN), 0), 0)',
        '  Ret -> emit(emit(emit(w0, OP_BREAK), 0), 0)',
    ),),
    "ftof-zero-as-nearest-away": ((
        BYTECODE,
        '  "ftof_zero" -> ROUND_ZERO',
        '  "ftof_zero" -> ROUND_NEAREST_AWAY',
    ),),
    "scalar-param-as-ptr": (
        (
            BYTECODE,
            'use lower.{kparam_ty, Kernel,',
            'use lower.{param_ty, Kernel,',
        ),
        (
            BYTECODE,
            'use prog.{trace2, cells, In, Out, TileProg, ByPtr, ',
            'use prog.{trace2, cells, In, Out, TileProg, ByPtr, ByValue, ',
        ),
        (
            BYTECODE,
            '    let (w1, pi) = ty(w, kparam_ty(kp))',
            '    let (w1, pi) = ty(w, param_ty(match kp {\n      ByPtr(d) -> d\n      ByValue(d) -> d\n    }))',
        ),
    ),
    "scalar-dtype-as-i32": (
        (
            BYTECODE,
            'use prog.{trace2, cells, In, Out, TileProg, ByPtr, ',
            'use prog.{trace2, cells, In, Out, TileProg, ByPtr, ByValue, ',
        ),
        (
            BYTECODE,
            '    let (w1, pi) = ty(w, kparam_ty(kp))',
            '    let (w1, pi) = ty(w, kparam_ty(match kp {\n      ByPtr(d) -> ByPtr(d)\n      ByValue(_d) -> ByValue("i32")\n    }))',
        ),
    ),
    "scalar-arg-index-shifted": ((
        LOWER,
        '    bind(l0, dst, Arg(param), num_tile([], dtype))',
        '    bind(l0, dst, Arg(param + 1), num_tile([], dtype))',
    ),),
    "out-along-twice-accepted": ((
        PROG,
        '} else if list.any(range(0, len(along)), j => list.any(range(0, j), i => along[i] == along[j])) {',
        '} else if false {',
    ),),
    # The one mutant that edits a KERNEL and not packages/tileir: flash_attn's
    # softmax scale read from its parameter goes back to the host constant it
    # was before tileir 0.12.0 (docs/tileir-k4-design.md 5, knife 5).
    'scale-baked-again': (('scripts/tile-golden/kernels.dawn', 'let s: Tile[A] = mma(tq, load_at(k, [j]).transpose(), 0.0) * scalar(scale)\n', 'let s: Tile[A] = mma(tq, load_at(k, [j]).transpose(), 0.0) * 0.17677669529663687\n'),),
    "fence-written-as-gdc-wait": ((
        BYTECODE,
        'emit_ref(emit_op(w0, OP_MEMORY_FENCE_ALIAS_TKO, Token), tok_in)',
        'emit_ref(emit_op(w0, OP_GDC_WAIT_TKO, Token), tok_in)',
    ),),
    "gdc-token-flag-unwritten": ((
        BYTECODE,
        'emit_ref(emit(emit_op(w0, code, Token), GDC_FLAG_TOKEN), tok_in)',
        'emit_ref(emit(emit_op(w0, code, Token), 0), tok_in)',
    ),),
    "gdc-operand-count-written": ((
        BYTECODE,
        'emit_ref(emit(emit_op(w0, code, Token), GDC_FLAG_TOKEN), tok_in)',
        'emit_ref(emit(emit(emit_op(w0, code, Token), GDC_FLAG_TOKEN), 1), tok_in)',
    ),),
    "e5m3-tag-as-e8m0": ((
        BYTECODE,
        '  "f8E5M3FNU" -> 130',
        '  "f8E5M3FNU" -> 18',
    ),),
    "type-tag-written-as-one-byte": ((
        BYTECODE,
        'fn num_ty(w: W, name: String) -> (W, Int) = ty_of(w, bytes.freeze(put_varint(bytes.buf(), num_tag(name))))',
        'fn num_ty(w: W, name: String) -> (W, Int) = ty_of(w, bytes.freeze(bytes.put(bytes.buf(), num_tag(name))))',
    ),),
    "producer-index-off-by-one": ((
        BYTECODE,
        'Some(bytes.freeze(put_varint(bytes.buf(), pi)))',
        'Some(bytes.freeze(put_varint(bytes.buf(), pi - 1)))',
    ),),
    "debug-line-off-by-one": ((
        RENDER,
        '    out = out ++ [(at, col)] ++ inside',
        '    out = out ++ [(at + 1, col)] ++ inside',
    ),),
    "debug-count-short": ((
        BYTECODE,
        'let b1 = put_varint(put_le(b0, 0, 4), len(ids))',
        'let b1 = put_varint(put_le(b0, 0, 4), len(ids) - 1)',
    ),),
    "producer-under-13-2-header": ((
        BYTECODE,
        'pub const BYTECODE_MINOR: Int = 4',
        'pub const BYTECODE_MINOR: Int = 2',
    ),),
}


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit("usage: mutate.py <mutant> <tree-root>")
    mutation, root = sys.argv[1], Path(sys.argv[2])
    if mutation not in MUTATIONS:
        raise SystemExit(f"unknown mutation: {mutation}")
    for rel, old, new in MUTATIONS[mutation]:
        path = root / rel
        text = path.read_text()
        count = text.count(old)
        if count != 1:
            raise SystemExit(f"{mutation}: mutation anchor in {rel} is not unique "
                             f"({count} matches)")
        path.write_text(text.replace(old, new))


if __name__ == "__main__":
    main()
