"""Tile-golden mutation anchors for the gqafa family."""

MUTATIONS = {
    'gqa-fa-drop-scale': (
        ('scripts/tile-golden/kernels.dawn', 'fn gqa_fa_score_scale(raw: Tile[F32], log2_scale: Tile[F32]) -> Tile[F32] !Dev =\n  raw * log2_scale', 'fn gqa_fa_score_scale(raw: Tile[F32], log2_scale: Tile[F32]) -> Tile[F32] !Dev =\n  raw'),
    ),
    'gqa-fa-drop-log2e': (
        ('scripts/tile-golden/kernels.dawn', 'fn gqa_fa_log2_scale(scale: Param[F32]) -> Tile[F32] !Dev =\n  scalar(scale) * f_const(F32, f32(1.4426950408889634))', 'fn gqa_fa_log2_scale(scale: Param[F32]) -> Tile[F32] !Dev =\n  scalar(scale)'),
    ),
    'gqa-fa-drop-prefix-mask': (
        ('scripts/tile-golden/kernels.dawn', 'fn gqa_fa_prefix_mask(scores: Tile[F32], k_col: Tile[I32], limit: Tile[I32]) -> Tile[F32] !Dev =\n  select(le_i(k_col, limit), scores, full(tile_shape(scores), f32(-INFINITY)))', 'fn gqa_fa_prefix_mask(scores: Tile[F32], k_col: Tile[I32], limit: Tile[I32]) -> Tile[F32] !Dev =\n  scores'),
    ),
    'gqa-fa-drop-causal-mask': (
        ('scripts/tile-golden/kernels.dawn', 'fn gqa_fa_causal_apply(scores: Tile[F32], k_col: Tile[I32], limit: Tile[I32], eff_kv: Tile[I32]) -> Tile[F32] !Dev =\n  select(gqa_fa_causal_pred(k_col, limit), scores, full(tile_shape(scores), f32(-INFINITY)))', 'fn gqa_fa_causal_apply(scores: Tile[F32], k_col: Tile[I32], limit: Tile[I32], eff_kv: Tile[I32]) -> Tile[F32] !Dev =\n  select(lt_i(k_col, eff_kv), scores, full(tile_shape(scores), f32(-INFINITY)))'),
    ),
    'gqa-fa-causal-strict-lt': (
        ('scripts/tile-golden/kernels.dawn', 'fn gqa_fa_causal_pred(k_col: Tile[I32], limit: Tile[I32]) -> Tile[Bool] !Dev =\n  le_i(k_col, limit)', 'fn gqa_fa_causal_pred(k_col: Tile[I32], limit: Tile[I32]) -> Tile[Bool] !Dev =\n  lt_i(k_col, limit)'),
    ),
    'gqa-fa-causal-drop-offset': (
        ('scripts/tile-golden/kernels.dawn', 'fn gqa_fa_causal_offset(eff_kv: Tile[I32], seq_q: Int) -> Tile[I32] !Dev =\n  sub_i(eff_kv, i_const(seq_q))', 'fn gqa_fa_causal_offset(eff_kv: Tile[I32], seq_q: Int) -> Tile[I32] !Dev =\n  i_const(0)'),
    ),
    'gqa-fa-causal-early-stop-short': (
        ('scripts/tile-golden/kernels.dawn', '  let c_blocks = div_i(add_i(causal_keys, i_const(bk - 1)), i_const(bk))\n  idx_of(min_i(idx_as_tile(total_blocks), c_blocks))', '  let c_blocks = div_i(add_i(causal_keys, i_const(bk - 1)), i_const(bk))\n  idx_of(max_i(i_const(1), sub_i(min_i(idx_as_tile(total_blocks), c_blocks), i_const(1))))'),
    ),
    'gqa-fa-drop-online-alpha': (
        ('scripts/tile-golden/kernels.dawn', 'fn gqa_fa_online_l(l: Tile[F32], alpha: Tile[F32], sum_p: Tile[F32]) -> Tile[F32] !Dev =\n  l * alpha + sum_p', 'fn gqa_fa_online_l(l: Tile[F32], alpha: Tile[F32], sum_p: Tile[F32]) -> Tile[F32] !Dev =\n  l + sum_p'),
    ),
    'gqa-fa-drop-v-rescale': (
        ('scripts/tile-golden/kernels.dawn', 'fn gqa_fa_online_acc[D: FloatDtype](p: Tile[F32], dt: Dtype[D], v_tile: Tile[D], acc: Tile[F32], alpha: Tile[F32]) -> Tile[F32] !Dev =\n  mma(p.to(dt), v_tile, acc * alpha)', 'fn gqa_fa_online_acc[D: FloatDtype](p: Tile[F32], dt: Dtype[D], v_tile: Tile[D], acc: Tile[F32], alpha: Tile[F32]) -> Tile[F32] !Dev =\n  mma(p.to(dt), v_tile, acc)'),
    ),
    'gqa-fa-ignore-kv-len': (
        ('scripts/tile-golden/kernels.dawn', 'fn gqa_fa_effective_len(kv_len: Param[I32], cap_kv: Int) -> Tile[I32] !Dev =\n  scalar(kv_len)', 'fn gqa_fa_effective_len(kv_len: Param[I32], cap_kv: Int) -> Tile[I32] !Dev =\n  i_const(cap_kv)'),
    ),
    'gqa-fa-out-roundup': (
        ('scripts/tile-golden/kernels.dawn', 'fn gqa_fa_out_cells(bhq: Int, seq_q: Int, d: Int, bq: Int) -> Cells =\n  cells([bhq, seq_q, d], [1, bq, d], along = [Axis(2), Axis(0), Axis(1)], squeeze = [0])', 'fn gqa_fa_out_cells(bhq: Int, seq_q: Int, d: Int, bq: Int) -> Cells =\n  cells([bhq, gqa_fa_ceil_mult(seq_q, bq), d], [1, bq, d], along = [Axis(2), Axis(0), Axis(1)], squeeze = [0])'),
    ),
}
