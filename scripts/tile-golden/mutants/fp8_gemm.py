"""Tile-golden mutation anchors for the fp8_gemm family."""

MUTATIONS = {
    'fp8-blk-drop-sa': (
        ('scripts/tile-golden/families/fp8_gemm/kernels.dawn', 'fn fp8_blk_load_sa(sa: Param[F32], kb: Idx) -> Tile[F32] !Dev =\n  load_at(sa, [fp8_blk_scale_kb(kb)])', 'fn fp8_blk_load_sa(_sa: Param[F32], _kb: Idx) -> Tile[F32] !Dev =\n  f_const(F32, f32(1.0))'),
    ),
    'fp8-blk-drop-sb': (
        ('scripts/tile-golden/families/fp8_gemm/kernels.dawn', 'fn fp8_blk_load_sb(sb: Param[F32], kb: Idx, tn: Int) -> Tile[F32] !Dev =\n  if tn == 128 { load_at(sb, [fp8_blk_scale_kb(kb)]) } else { load_at(sb, [fp8_blk_scale_kb(kb), fp8_blk_sb_col()]) }', 'fn fp8_blk_load_sb(_sb: Param[F32], _kb: Idx, _tn: Int) -> Tile[F32] !Dev =\n  f_const(F32, f32(1.0))'),
    ),
    'fp8-blk-no-reset-mma': (
        ('scripts/tile-golden/families/fp8_gemm/kernels.dawn', 'fn fp8_blk_step(ta: Tile[F8E4M3FN], tb: Tile[F8E4M3FN], scale: Tile[F32],\n  acc: Tile[F32], zero_tile: Tile[F32], tm: Int, tn: Int) -> Tile[F32] !Dev = {\n  let tile_acc = fp8_blk_mma(ta, tb, zero_tile, tm, tn)\n  fma(tile_acc, scale, acc)\n}', 'fn fp8_blk_step(ta: Tile[F8E4M3FN], tb: Tile[F8E4M3FN], scale: Tile[F32],\n  acc: Tile[F32], _zero_tile: Tile[F32], tm: Int, tn: Int) -> Tile[F32] !Dev = {\n  let raw_acc = fp8_blk_mma(ta, tb, acc, tm, tn)\n  mul(raw_acc, scale)\n}'),
    ),
    'fp8-blk-bad-k-scale-idx': (
        ('scripts/tile-golden/families/fp8_gemm/kernels.dawn', 'fn fp8_blk_scale_kb(kb: Idx) -> Idx !Dev = kb', 'fn fp8_blk_scale_kb(_kb: Idx) -> Idx !Dev = idx_const(0)'),
    ),
    'fp8-blk-bad-sb-n-idx': (
        ('scripts/tile-golden/families/fp8_gemm/kernels.dawn', 'fn fp8_blk_sb_col() -> Idx !Dev = idx_div(block_id(1), idx_const(2))', 'fn fp8_blk_sb_col() -> Idx !Dev = idx_div(block_id(1), idx_const(1))'),
    ),
    'fp8-blk-swap-ab': (
        ('scripts/tile-golden/families/fp8_gemm/kernels.dawn', 'fn fp8_blk_mma_sq(ta: Tile[F8E4M3FN], tb: Tile[F8E4M3FN], init: Tile[F32]) -> Tile[F32] !Dev =\n  mma(ta, tb, init)', 'fn fp8_blk_mma_sq(ta: Tile[F8E4M3FN], tb: Tile[F8E4M3FN], init: Tile[F32]) -> Tile[F32] !Dev =\n  mma(tb.transpose(), ta.transpose(), init)'),
    ),
    'fp8-mxfp8-swap-scales': (
        ('scripts/tile-golden/families/fp8_gemm/kernels.dawn', 'fn fp8_mxfp8_mma_sq(ta: Tile[F8E4M3FN], tb: Tile[F8E4M3FN], acc: Tile[F32],\n  tsa: Tile[F8E8M0FNU], tsb: Tile[F8E8M0FNU]) -> Tile[F32] !Dev =\n  mma_scaled(ta, tb, acc, tsa, tsb)', 'fn fp8_mxfp8_mma_sq(ta: Tile[F8E4M3FN], tb: Tile[F8E4M3FN], acc: Tile[F32],\n  tsa: Tile[F8E8M0FNU], tsb: Tile[F8E8M0FNU]) -> Tile[F32] !Dev =\n  mma_scaled(ta, tb, acc, tsb.transpose(), tsa.transpose())'),
    ),
    'fp8-mxfp8-bad-k-scale': (
        ('scripts/tile-golden/families/fp8_gemm/kernels.dawn', 'fn fp8_mxfp8_scale_kb(kb: Idx) -> Idx !Dev = kb', 'fn fp8_mxfp8_scale_kb(_kb: Idx) -> Idx !Dev = idx_const(0)'),
    ),
}
