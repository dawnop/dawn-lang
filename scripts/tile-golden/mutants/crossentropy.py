"""Tile-golden mutation anchors for the crossentropy family."""

MUTATIONS = {
    'ce-drop-pad-neginf': (
        ('scripts/tile-golden/kernels.dawn', 'fn ce_in_cells(rows: Int, vocab: Int, bv: Int) -> Cells =\n  cells([rows, vocab], [1, bv], along = [Axis(0), Free], pad = PadNegInf)', 'fn ce_in_cells(rows: Int, vocab: Int, bv: Int) -> Cells =\n  cells([rows, vocab], [1, bv], along = [Axis(0), Free], pad = PadZero)'),
    ),
    'ce-drop-online-alpha': (
        ('scripts/tile-golden/kernels.dawn', 'fn ce_online_add(l: Tile[F32], alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  l * alpha + sum_blk', 'fn ce_online_add(l: Tile[F32], alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  l + sum_blk'),
    ),
    'ce-drop-shift-m': (
        ('scripts/tile-golden/kernels.dawn', 'fn ce_shift(t: Tile[F32], m: Tile[F32]) -> Tile[F32] !Dev =\n  t - m', 'fn ce_shift(t: Tile[F32], m: Tile[F32]) -> Tile[F32] !Dev =\n  t'),
    ),
    'ce-drop-target-sub': (
        ('scripts/tile-golden/kernels.dawn', 'fn ce_nll_value(m: Tile[F32], z_tgt: Tile[F32], log_l: Tile[F32]) -> Tile[F32] !Dev =\n  (m - z_tgt) + log_l', 'fn ce_nll_value(m: Tile[F32], z_tgt: Tile[F32], log_l: Tile[F32]) -> Tile[F32] !Dev =\n  m + log_l'),
    ),
    'ce-bad-tgt-block': (
        ('scripts/tile-golden/kernels.dawn', 'fn ce_target_block(tgt: Tile[I32], bv: Int) -> Tile[I32] !Dev =\n  div_i(tgt, i_const(bv))', 'fn ce_target_block(tgt: Tile[I32], bv: Int) -> Tile[I32] !Dev =\n  i_const(0)'),
    ),
    'ce-drop-tgt-col-mask': (
        ('scripts/tile-golden/kernels.dawn', 'fn ce_tgt_mask(cols: Tile[I32], tgt: Tile[I32], vocab: Int) -> Tile[Bool] !Dev =\n  eq_i(cols, tgt) & lt_i(cols, i_const(vocab))', 'fn ce_tgt_mask(cols: Tile[I32], tgt: Tile[I32], vocab: Int) -> Tile[Bool] !Dev =\n  eq_i(cols, tgt)'),
    ),
    'ce-drop-ignore-guard': (
        ('scripts/tile-golden/kernels.dawn', 'fn ce_is_ignored(tgt: Tile[I32], ign: Tile[I32]) -> Tile[Bool] !Dev =\n  eq_i(tgt, ign)', 'fn ce_is_ignored(tgt: Tile[I32], ign: Tile[I32]) -> Tile[Bool] !Dev =\n  eq_i(i_const(0), i_const(1))'),
    ),
    'ce-hardcode-ignore-100': (
        ('scripts/tile-golden/kernels.dawn', 'fn ce_ignore_value(ignore_index: Param[I32]) -> Tile[I32] !Dev =\n  scalar(ignore_index)', 'fn ce_ignore_value(ignore_index: Param[I32]) -> Tile[I32] !Dev =\n  i_const(-100)'),
    ),
    'ce-lse-wrong-sign': (
        ('scripts/tile-golden/kernels.dawn', 'fn ce_lse_value(m: Tile[F32], log_l: Tile[F32]) -> Tile[F32] !Dev =\n  m + log_l', 'fn ce_lse_value(m: Tile[F32], log_l: Tile[F32]) -> Tile[F32] !Dev =\n  m - log_l'),
    ),
    'ce-smooth-drop-tail-mask': (
        ('scripts/tile-golden/kernels.dawn', 'fn ce_smooth_mask(cols: Tile[I32], vocab: Int) -> Tile[Bool] !Dev =\n  lt_i(cols, i_const(vocab))', 'fn ce_smooth_mask(cols: Tile[I32], vocab: Int) -> Tile[Bool] !Dev =\n  eq_i(cols, cols)'),
    ),
    'ce-reduce-count-ignored': (
        ('scripts/tile-golden/kernels.dawn', 'fn ce_reduce_divide(total: Tile[F32], count: Tile[F32], rows: Int) -> Tile[F32] !Dev =\n  total / count', 'fn ce_reduce_divide(total: Tile[F32], count: Tile[F32], rows: Int) -> Tile[F32] !Dev =\n  total / f_const(F32, f32(to_float(rows)))'),
    ),
}
