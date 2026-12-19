"""Tile-golden mutation anchors for the softmax family."""

MUTATIONS = {
    'softmax-no-max-subtract': (
        ('scripts/tile-golden/kernels.dawn', 'fn softmax_shift(t: Tile[F32], m: Tile[F32]) -> Tile[F32] !Dev =\n  t - m', 'fn softmax_shift(t: Tile[F32], _m: Tile[F32]) -> Tile[F32] !Dev =\n  t'),
    ),
    'softmax-pad-zero': (
        ('scripts/tile-golden/kernels.dawn', 'fn softmax_in_cells(rows: Int, cols: Int, block: Int) -> Cells =\n  cells([rows, cols], [1, block], along = [Axis(0), Free], pad = PadNegInf)', 'fn softmax_in_cells(rows: Int, cols: Int, block: Int) -> Cells =\n  cells([rows, cols], [1, block], along = [Axis(0), Free], pad = PadZero)'),
    ),
    'softmax-pad-posinf': (
        ('scripts/tile-golden/kernels.dawn', 'fn softmax_in_cells(rows: Int, cols: Int, block: Int) -> Cells =\n  cells([rows, cols], [1, block], along = [Axis(0), Free], pad = PadNegInf)', 'fn softmax_in_cells(rows: Int, cols: Int, block: Int) -> Cells =\n  cells([rows, cols], [1, block], along = [Axis(0), Free], pad = PadPosInf)'),
    ),
    'softmax-no-pad': (
        ('scripts/tile-golden/kernels.dawn', 'fn softmax_in_cells(rows: Int, cols: Int, block: Int) -> Cells =\n  cells([rows, cols], [1, block], along = [Axis(0), Free], pad = PadNegInf)', 'fn softmax_in_cells(rows: Int, cols: Int, block: Int) -> Cells =\n  cells([rows, cols], [1, block], along = [Axis(0), Free], pad = NoPadding)'),
    ),
    'softmax-online-drop-alpha': (
        ('scripts/tile-golden/kernels.dawn', 'fn softmax_online_add[D](_dt: Dtype[D], l: Tile[F32], alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  l * alpha + sum_blk', 'fn softmax_online_add[D](_dt: Dtype[D], l: Tile[F32], _alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  l + sum_blk'),
    ),
    'softmax-online-zero-alpha': (
        ('scripts/tile-golden/kernels.dawn', 'fn softmax_online_add[D](_dt: Dtype[D], l: Tile[F32], alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  l * alpha + sum_blk', 'fn softmax_online_add[D](_dt: Dtype[D], _l: Tile[F32], _alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  sum_blk'),
    ),
    'softmax-causal-drop-mask': (
        ('scripts/tile-golden/kernels.dawn', 'fn softmax_apply_causal(raw: Tile[F32], k: Idx, block: Int, offset: Param[I32]) -> Tile[F32] !Dev = {\n  let col_j = coord(k * idx_const(block), [1, block], 1, 1)\n  let limit = softmax_causal_limit(offset)\n  select(softmax_causal_mask(col_j, limit), raw, f_const(F32, f32(-INFINITY)))\n}', 'fn softmax_apply_causal(raw: Tile[F32], _k: Idx, _block: Int, _offset: Param[I32]) -> Tile[F32] !Dev =\n  raw'),
    ),
    'softmax-causal-strict-lt': (
        ('scripts/tile-golden/kernels.dawn', 'fn softmax_causal_mask(col_j: Tile[I32], limit: Tile[I32]) -> Tile[Bool] !Dev =\n  le_i(col_j, limit)', 'fn softmax_causal_mask(col_j: Tile[I32], limit: Tile[I32]) -> Tile[Bool] !Dev =\n  lt_i(col_j, limit)'),
    ),
    'softmax-causal-drop-offset': (
        ('scripts/tile-golden/kernels.dawn', 'fn softmax_causal_limit(offset: Param[I32]) -> Tile[I32] !Dev =\n  add_i(idx_as_tile(block_id(0)), scalar(offset))', 'fn softmax_causal_limit(_offset: Param[I32]) -> Tile[I32] !Dev =\n  idx_as_tile(block_id(0))'),
    ),
    'softmax-narrow-acc': (
        ('scripts/tile-golden/kernels.dawn', 'fn softmax_chunk_sum[D](_dt: Dtype[D], ex: Tile[F32], block: Int) -> Tile[F32] !Dev =\n  reduce_sum(reshape(ex, [block]), dim = 0)', 'fn softmax_chunk_sum[D](dt: Dtype[D], ex: Tile[F32], block: Int) -> Tile[F32] !Dev =\n  reduce_sum(reshape(ex.to(dt), [block]), dim = 0).to(F32)'),
        ('scripts/tile-golden/kernels.dawn', 'fn softmax_online_add[D](_dt: Dtype[D], l: Tile[F32], alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  l * alpha + sum_blk', 'fn softmax_online_add[D](dt: Dtype[D], l: Tile[F32], alpha: Tile[F32], sum_blk: Tile[F32]) -> Tile[F32] !Dev =\n  add(mul(l.to(dt), alpha.to(dt)), sum_blk.to(dt)).to(F32)'),
    ),
    'softmax-out-roundup': (
        ('scripts/tile-golden/kernels.dawn', 'fn softmax_out_cells(rows: Int, cols: Int, out_tile: Int) -> Cells =\n  cells([rows, cols], [1, out_tile])', 'fn softmax_out_cells(rows: Int, _cols: Int, out_tile: Int) -> Cells =\n  cells([rows, out_tile], [1, out_tile])'),
    ),
}
