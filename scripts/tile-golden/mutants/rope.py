"""Tile-golden mutation anchors for the rope family."""

MUTATIONS = {
    'rope-sign-flip-y0': (
        ('scripts/tile-golden/kernels.dawn', 'fn rope_rot_y0[D](_dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  x0 * c - x1 * s', 'fn rope_rot_y0[D](_dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  x0 * c + x1 * s'),
    ),
    'rope-sign-flip-y1': (
        ('scripts/tile-golden/kernels.dawn', 'fn rope_rot_y1[D](_dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  x0 * s + x1 * c', 'fn rope_rot_y1[D](_dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  x1 * c - x0 * s'),
    ),
    'rope-swap-cos-sin': (
        ('scripts/tile-golden/kernels.dawn', 'fn rope_trig_pair(cs: Param[F32], sn: Param[F32], pos_offset: Param[I32], max_seq: Int, block_s: Int,\n  half_d: Int) -> (Tile[F32], Tile[F32]) !Dev =\n  (rope_trig_prep(rope_trig_tile(cs, pos_offset, max_seq, block_s, half_d)),\n    rope_trig_prep(rope_trig_tile(sn, pos_offset, max_seq, block_s, half_d)))', 'fn rope_trig_pair(cs: Param[F32], sn: Param[F32], pos_offset: Param[I32], max_seq: Int, block_s: Int,\n  half_d: Int) -> (Tile[F32], Tile[F32]) !Dev =\n  (rope_trig_prep(rope_trig_tile(sn, pos_offset, max_seq, block_s, half_d)),\n    rope_trig_prep(rope_trig_tile(cs, pos_offset, max_seq, block_s, half_d)))'),
    ),
    'rope-drop-pos-offset': (
        ('scripts/tile-golden/kernels.dawn', 'fn rope_trig_row(pos_offset: Param[I32], block_s: Int) -> Idx !Dev =\n  tile_at(block_id(1), block_s) + idx_of(scalar(pos_offset))', 'fn rope_trig_row(_pos_offset: Param[I32], block_s: Int) -> Idx !Dev =\n  tile_at(block_id(1), block_s)'),
    ),
    'rope-offset-as-tile': (
        ('scripts/tile-golden/kernels.dawn', 'fn rope_trig_row(pos_offset: Param[I32], block_s: Int) -> Idx !Dev =\n  tile_at(block_id(1), block_s) + idx_of(scalar(pos_offset))', 'fn rope_trig_row(pos_offset: Param[I32], block_s: Int) -> Idx !Dev =\n  tile_at(block_id(1), block_s) + tile_at(idx_of(div_i(scalar(pos_offset), i_const(block_s))), block_s)'),
    ),
    'rope-half-as-interleaved': (
        ('scripts/tile-golden/kernels.dawn', 'rope_record_impl(name, dt, out, arch, shape, false, plan, at)', 'rope_record_impl(name, dt, out, arch, shape, true, plan, at)'),
    ),
    'rope-interleaved-as-half': (
        ('scripts/tile-golden/kernels.dawn', 'rope_record_impl(name, dt, out, arch, shape, true, plan, at)', 'rope_record_impl(name, dt, out, arch, shape, false, plan, at)'),
    ),
    'rope-narrow-rotate': (
        ('scripts/tile-golden/kernels.dawn', 'fn rope_rot_y0[D](_dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  x0 * c - x1 * s', 'fn rope_rot_y0[D](dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  sub(mul(x0.to(dt), c.to(dt)), mul(x1.to(dt), s.to(dt))).to(F32)'),
        ('scripts/tile-golden/kernels.dawn', 'fn rope_rot_y1[D](_dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  x0 * s + x1 * c', 'fn rope_rot_y1[D](dt: Dtype[D], x0: Tile[F32], x1: Tile[F32], c: Tile[F32], s: Tile[F32]) -> Tile[F32] !Dev =\n  add(mul(x0.to(dt), s.to(dt)), mul(x1.to(dt), c.to(dt))).to(F32)'),
    ),
    'rope-out-roundup': (
        ('scripts/tile-golden/kernels.dawn', 'fn rope_out_cells(bh: Int, seq: Int, head_dim: Int, block_s: Int) -> Cells =\n  cells([bh, seq, head_dim], [1, block_s, head_dim], along = [Axis(0), Axis(1), Axis(2)], squeeze = [0])', 'fn rope_out_cells(bh: Int, seq: Int, head_dim: Int, block_s: Int) -> Cells =\n  cells([bh, k_blocks(seq, block_s) * block_s, head_dim], [1, block_s, head_dim], along = [Axis(0), Axis(1), Axis(2)], squeeze = [0])'),
    ),
    'rope-trig-narrow-bf16': (
        ('scripts/tile-golden/kernels.dawn', 'fn rope_trig_prep(t: Tile[F32]) -> Tile[F32] !Dev =\n  t', 'fn rope_trig_prep(t: Tile[F32]) -> Tile[F32] !Dev =\n  t.to(BF16).to(F32)'),
    ),
    'rope-drop-y1-store': (
        ('scripts/tile-golden/kernels.dawn', 'fn rope_half_store_y1[O](out: Param[O], y1: Tile[O]) -> Unit !Dev =\n  store_sub(out, [0, 1], y1)', 'fn rope_half_store_y1[O](_out: Param[O], _y1: Tile[O]) -> Unit !Dev =\n  ()'),
        ('scripts/tile-golden/kernels.dawn', 'fn rope_interleaved_cat[D](y0: Tile[D], y1: Tile[D]) -> Tile[D] !Dev =\n  cat(y0, y1, 2)', 'fn rope_interleaved_cat[D](y0: Tile[D], _y1: Tile[D]) -> Tile[D] !Dev =\n  cat(y0, y0, 2)'),
    ),
}
