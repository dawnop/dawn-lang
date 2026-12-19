"""Tile-golden mutation anchors for the splitkv family."""

MUTATIONS = {
    'splitkv-bad-kv-start': (
        ('scripts/tile-golden/kernels.dawn', 'fn split_kv_blk_start(split_id: Tile[I32], blocks_per_split: Tile[I32], total_blocks: Tile[I32]) -> Tile[I32] !Dev =\n  min_i(mul_i(split_id, blocks_per_split), total_blocks)', 'fn split_kv_blk_start(split_id: Tile[I32], blocks_per_split: Tile[I32], total_blocks: Tile[I32]) -> Tile[I32] !Dev =\n  min_i(i_const(0), total_blocks)'),
    ),
    'splitkv-short-kv-end': (
        ('scripts/tile-golden/kernels.dawn', 'fn split_kv_blk_end(blk_start: Tile[I32], blocks_per_split: Tile[I32], total_blocks: Tile[I32]) -> Tile[I32] !Dev =\n  min_i(add_i(blk_start, blocks_per_split), total_blocks)', 'fn split_kv_blk_end(blk_start: Tile[I32], blocks_per_split: Tile[I32], total_blocks: Tile[I32]) -> Tile[I32] !Dev =\n  min_i(add_i(blk_start, blocks_per_split), max_i(i_const(1), sub_i(total_blocks, i_const(1))))'),
    ),
    'splitkv-drop-scale': (
        ('scripts/tile-golden/kernels.dawn', 'fn split_kv_default_scale(d: Int) -> Float =\n  if d == 64 { 0.125 } else { 0.08838834764831845 }', 'fn split_kv_default_scale(d: Int) -> Float =\n  if d == 64 { 1.0 } else { 1.0 }'),
    ),
    'splitkv-drop-log2e': (
        ('scripts/tile-golden/kernels.dawn', 'fn split_kv_log2_scale(eff_scale: Float) -> Tile[F32] !Dev =\n  f_const(F32, f32(eff_scale * 1.4426950408889634))', 'fn split_kv_log2_scale(eff_scale: Float) -> Tile[F32] !Dev =\n  f_const(F32, f32(eff_scale))'),
    ),
    'splitkv-drop-tail-mask': (
        ('scripts/tile-golden/kernels.dawn', 'fn split_kv_tail_mask(scores: Tile[F32], k_col: Tile[I32], max_valid_k: Tile[I32]) -> Tile[F32] !Dev =\n  select(le_i(k_col, max_valid_k), scores, full(tile_shape(scores), f32(-INFINITY)))', 'fn split_kv_tail_mask(scores: Tile[F32], k_col: Tile[I32], max_valid_k: Tile[I32]) -> Tile[F32] !Dev =\n  scores'),
    ),
    'splitkv-ignore-kv-len': (
        ('scripts/tile-golden/kernels.dawn', 'fn split_kv_effective_len(kv_len: Param[I32], cap_kv: Int) -> Tile[I32] !Dev =\n  scalar(kv_len)', 'fn split_kv_effective_len(kv_len: Param[I32], cap_kv: Int) -> Tile[I32] !Dev =\n  i_const(cap_kv)'),
    ),
    'splitkv-drop-empty-guard': (
        ('scripts/tile-golden/kernels.dawn', 'fn split_kv_finalize_o(has_work: Tile[Bool], acc: Tile[F32], l: Tile[F32], bm: Int, d: Int) -> Tile[F32] !Dev = {\n  let safe_l = select(has_work, l, full([bm, 1], f32(1.0)))\n  select(broadcast(has_work, [bm, d]), div(acc, safe_l, approx = true, ftz = true), full([bm, d], f32(0.0)))\n}', 'fn split_kv_finalize_o(has_work: Tile[Bool], acc: Tile[F32], l: Tile[F32], bm: Int, d: Int) -> Tile[F32] !Dev =\n  div(acc, l, approx = true, ftz = true)'),
    ),
    'splitkv-part-drop-online-alpha': (
        ('scripts/tile-golden/kernels.dawn', 'fn split_kv_online_acc[D: FloatDtype](p: Tile[F32], dt: Dtype[D], v_tile: Tile[D], acc: Tile[F32], alpha: Tile[F32]) -> Tile[F32] !Dev =\n  mma(p.to(dt), v_tile, acc * alpha)', 'fn split_kv_online_acc[D: FloatDtype](p: Tile[F32], dt: Dtype[D], v_tile: Tile[D], acc: Tile[F32], alpha: Tile[F32]) -> Tile[F32] !Dev =\n  mma(p.to(dt), v_tile, acc)'),
    ),
    'splitkv-part-wrong-lse': (
        ('scripts/tile-golden/kernels.dawn', 'fn split_kv_finalize_lse(has_work: Tile[Bool], m: Tile[F32], l: Tile[F32], bm: Int) -> Tile[F32] !Dev = {\n  let safe_l = select(has_work, l, full([bm, 1], f32(1.0)))\n  select(has_work, m + log2(safe_l), full([bm, 1], f32(-INFINITY)))\n}', 'fn split_kv_finalize_lse(has_work: Tile[Bool], m: Tile[F32], l: Tile[F32], bm: Int) -> Tile[F32] !Dev =\n  select(has_work, m, full([bm, 1], f32(-INFINITY)))'),
    ),
    'splitkv-combine-drop-lse-max': (
        ('scripts/tile-golden/kernels.dawn', 'fn split_kv_combine_weight(lse_s: Tile[F32], lse_max: Tile[F32]) -> Tile[F32] !Dev =\n  exp2(lse_s - lse_max, ftz = true)', 'fn split_kv_combine_weight(lse_s: Tile[F32], lse_max: Tile[F32]) -> Tile[F32] !Dev =\n  exp2(lse_s, ftz = true)'),
    ),
    'splitkv-combine-unweighted-avg': (
        ('scripts/tile-golden/kernels.dawn', 'fn split_kv_combine_step(lse_s: Tile[F32], lse_max: Tile[F32]) -> Tile[F32] !Dev =\n  split_kv_combine_weight(lse_s, lse_max)', 'fn split_kv_combine_step(lse_s: Tile[F32], lse_max: Tile[F32]) -> Tile[F32] !Dev =\n  select(gt(lse_s, full(tile_shape(lse_s), f32(-INFINITY))), full(tile_shape(lse_s), f32(1.0)), full(tile_shape(lse_s), f32(0.0)))'),
    ),
}
