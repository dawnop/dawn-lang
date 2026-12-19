"""Tile-golden mutation anchors for the rmsnorm family."""

MUTATIONS = {
    'rmsnorm-div-padded-d': (
        ('scripts/tile-golden/kernels.dawn', 'fn rmsnorm_denom(dim: Int, _out_tile: Int) -> Tile[F32] !Dev =\n  f_const(F32, f32(to_float(dim)))', 'fn rmsnorm_denom(_dim: Int, out_tile: Int) -> Tile[F32] !Dev =\n  f_const(F32, f32(to_float(out_tile)))'),
    ),
    'rmsnorm-drop-eps': (
        ('scripts/tile-golden/kernels.dawn', 'fn rmsnorm_rms(sq: Tile[F32], dim: Int, out_tile: Int, eps: Param[F32]) -> Tile[F32] !Dev =\n  sqrt(sq / rmsnorm_denom(dim, out_tile) + scalar(eps))', 'fn rmsnorm_rms(sq: Tile[F32], dim: Int, out_tile: Int, _eps: Param[F32]) -> Tile[F32] !Dev =\n  sqrt(sq / rmsnorm_denom(dim, out_tile))'),
    ),
    'rmsnorm-eps-outside-sqrt': (
        ('scripts/tile-golden/kernels.dawn', 'fn rmsnorm_rms(sq: Tile[F32], dim: Int, out_tile: Int, eps: Param[F32]) -> Tile[F32] !Dev =\n  sqrt(sq / rmsnorm_denom(dim, out_tile) + scalar(eps))', 'fn rmsnorm_rms(sq: Tile[F32], dim: Int, out_tile: Int, eps: Param[F32]) -> Tile[F32] !Dev =\n  sqrt(sq / rmsnorm_denom(dim, out_tile)) + scalar(eps)'),
    ),
    'rmsnorm-narrow-acc': (
        ('scripts/tile-golden/kernels.dawn', 'fn rmsnorm_chunk_sq[D](_dt: Dtype[D], h: Tile[F32], block: Int) -> Tile[F32] !Dev =\n  reduce_sum(reshape(h * h, [block]), dim = 0)', 'fn rmsnorm_chunk_sq[D](dt: Dtype[D], h: Tile[F32], block: Int) -> Tile[F32] !Dev = {\n  let hn = h.to(dt)\n  reduce_sum(reshape(mul(hn, hn), [block]), dim = 0).to(F32)\n}'),
    ),
    'rmsnorm-drop-gamma': (
        ('scripts/tile-golden/kernels.dawn', 'fn rmsnorm_apply[D](_dt: Dtype[D], h: Tile[F32], rms: Tile[F32], g: Tile[F32]) -> Tile[F32] !Dev =\n  (h / rms) * g', 'fn rmsnorm_apply[D](_dt: Dtype[D], h: Tile[F32], rms: Tile[F32], _g: Tile[F32]) -> Tile[F32] !Dev =\n  h / rms'),
    ),
    'rmsnorm-early-narrow': (
        ('scripts/tile-golden/kernels.dawn', 'fn rmsnorm_apply[D](_dt: Dtype[D], h: Tile[F32], rms: Tile[F32], g: Tile[F32]) -> Tile[F32] !Dev =\n  (h / rms) * g', 'fn rmsnorm_apply[D](dt: Dtype[D], h: Tile[F32], rms: Tile[F32], g: Tile[F32]) -> Tile[F32] !Dev =\n  (h / rms).to(dt).to(F32) * g.to(dt).to(F32)'),
    ),
    'rmsnorm-drop-residual': (
        ('scripts/tile-golden/kernels.dawn', 'fn rmsnorm_residual[D](x: Tile[D], res: Tile[D]) -> Tile[F32] !Dev =\n  x.to(F32) + res.to(F32)', 'fn rmsnorm_residual[D](x: Tile[D], _res: Tile[D]) -> Tile[F32] !Dev =\n  x.to(F32)'),
    ),
    'rmsnorm-out-roundup': (
        ('scripts/tile-golden/kernels.dawn', 'fn rmsnorm_out_cells(rows: Int, dim: Int, out_tile: Int) -> Cells =\n  cells([rows, dim], [1, out_tile])', 'fn rmsnorm_out_cells(rows: Int, _dim: Int, out_tile: Int) -> Cells =\n  cells([rows, out_tile], [1, out_tile])'),
    ),
    'rmsnorm-pad-posinf': (
        ('scripts/tile-golden/kernels.dawn', 'fn rmsnorm_in_cells(rows: Int, dim: Int, block: Int) -> Cells =\n  cells([rows, dim], [1, block], along = [Axis(0), Free], pad = PadZero)', 'fn rmsnorm_in_cells(rows: Int, dim: Int, block: Int) -> Cells =\n  cells([rows, dim], [1, block], along = [Axis(0), Free], pad = PadPosInf)'),
    ),
    'rmsnorm-no-pad': (
        ('scripts/tile-golden/kernels.dawn', 'fn rmsnorm_in_cells(rows: Int, dim: Int, block: Int) -> Cells =\n  cells([rows, dim], [1, block], along = [Axis(0), Free], pad = PadZero)', 'fn rmsnorm_in_cells(rows: Int, dim: Int, block: Int) -> Cells =\n  cells([rows, dim], [1, block], along = [Axis(0), Free], pad = NoPadding)'),
    ),
    'rmsnorm-use-rsqrt': (
        ('scripts/tile-golden/kernels.dawn', 'fn rmsnorm_rms(sq: Tile[F32], dim: Int, out_tile: Int, eps: Param[F32]) -> Tile[F32] !Dev =\n  sqrt(sq / rmsnorm_denom(dim, out_tile) + scalar(eps))', 'fn rmsnorm_rms(sq: Tile[F32], dim: Int, out_tile: Int, eps: Param[F32]) -> Tile[F32] !Dev =\n  rsqrt(sq / rmsnorm_denom(dim, out_tile) + scalar(eps))'),
        ('scripts/tile-golden/kernels.dawn', 'fn rmsnorm_apply[D](_dt: Dtype[D], h: Tile[F32], rms: Tile[F32], g: Tile[F32]) -> Tile[F32] !Dev =\n  (h / rms) * g', 'fn rmsnorm_apply[D](_dt: Dtype[D], h: Tile[F32], rms: Tile[F32], g: Tile[F32]) -> Tile[F32] !Dev =\n  (h * rms) * g'),
    ),
}
