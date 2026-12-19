"""Tile-golden mutation anchors for the swiglu family."""

MUTATIONS = {
    'swiglu-drop-silu': (
        ('scripts/tile-golden/kernels.dawn', 'fn swiglu_silu[D](_dt: Dtype[D], gf: Tile[F32]) -> Tile[F32] !Dev =\n  gf / swiglu_denom(gf)', 'fn swiglu_silu[D](_dt: Dtype[D], gf: Tile[F32]) -> Tile[F32] !Dev =\n  gf'),
    ),
    'swiglu-swap-gate-up': (
        ('scripts/tile-golden/kernels.dawn', 'fn swiglu_math[D, O](dt: Dtype[D], g: Tile[D], u: Tile[D], out_dt: Dtype[O]) -> Tile[O] !Dev = {\n  let gf = g.to(F32)\n  let uf = u.to(F32)\n  swiglu_cast_out(swiglu_mul(dt, swiglu_silu(dt, gf), uf), out_dt)\n}', 'fn swiglu_math[D, O](dt: Dtype[D], g: Tile[D], u: Tile[D], out_dt: Dtype[O]) -> Tile[O] !Dev = {\n  let gf = u.to(F32)\n  let uf = g.to(F32)\n  swiglu_cast_out(swiglu_mul(dt, swiglu_silu(dt, gf), uf), out_dt)\n}'),
    ),
    'swiglu-exp-pos-sign': (
        ('scripts/tile-golden/kernels.dawn', 'fn swiglu_exp_arg(gf: Tile[F32]) -> Tile[F32] !Dev =\n  -gf', 'fn swiglu_exp_arg(gf: Tile[F32]) -> Tile[F32] !Dev =\n  gf'),
    ),
    'swiglu-drop-one': (
        ('scripts/tile-golden/kernels.dawn', 'fn swiglu_denom(gf: Tile[F32]) -> Tile[F32] !Dev =\n  f_const(F32, f32(1.0)) + exp(swiglu_exp_arg(gf))', 'fn swiglu_denom(gf: Tile[F32]) -> Tile[F32] !Dev =\n  exp(swiglu_exp_arg(gf))'),
    ),
    'swiglu-drop-up': (
        ('scripts/tile-golden/kernels.dawn', 'fn swiglu_mul[D](_dt: Dtype[D], s: Tile[F32], uf: Tile[F32]) -> Tile[F32] !Dev =\n  s * uf', 'fn swiglu_mul[D](_dt: Dtype[D], s: Tile[F32], _uf: Tile[F32]) -> Tile[F32] !Dev =\n  s'),
    ),
    'swiglu-packed-pad-offset': (
        ('scripts/tile-golden/kernels.dawn', 'fn swiglu_packed_up_offset(dim: Int) -> Int =\n  dim', 'fn swiglu_packed_up_offset(dim: Int) -> Int =\n  swiglu_ceil_pow2(dim)'),
    ),
    'swiglu-packed-wrong-stride': (
        ('scripts/tile-golden/kernels.dawn', 'fn swiglu_packed_stride(dim: Int) -> Int =\n  2 * dim', 'fn swiglu_packed_stride(dim: Int) -> Int =\n  dim'),
    ),
    'swiglu-narrow-silu': (
        ('scripts/tile-golden/kernels.dawn', 'fn swiglu_silu[D](_dt: Dtype[D], gf: Tile[F32]) -> Tile[F32] !Dev =\n  gf / swiglu_denom(gf)', 'fn swiglu_silu[D](dt: Dtype[D], gf: Tile[F32]) -> Tile[F32] !Dev =\n  gf / add(f_const(F32, f32(1.0)).to(dt), exp(swiglu_exp_arg(gf)).to(dt)).to(F32)'),
    ),
    'swiglu-early-narrow-mul': (
        ('scripts/tile-golden/kernels.dawn', 'fn swiglu_mul[D](_dt: Dtype[D], s: Tile[F32], uf: Tile[F32]) -> Tile[F32] !Dev =\n  s * uf', 'fn swiglu_mul[D](dt: Dtype[D], s: Tile[F32], uf: Tile[F32]) -> Tile[F32] !Dev =\n  (s * uf).to(dt).to(F32)'),
    ),
    'swiglu-narrow-trunc': (
        ('scripts/tile-golden/kernels.dawn', 'fn swiglu_cast_out[O](y: Tile[F32], out_dt: Dtype[O]) -> Tile[O] !Dev =\n  y.to(out_dt)', 'fn swiglu_cast_out[O](y: Tile[F32], out_dt: Dtype[O]) -> Tile[O] !Dev =\n  if dtype_name(out_dt) == "f32" { y.to(out_dt) } else { float_to_float(y, out_dt, rounding = TowardZero) }'),
    ),
    'swiglu-out-roundup': (
        ('scripts/tile-golden/kernels.dawn', 'fn swiglu_out_cells(rows: Int, dim: Int, bm: Int, bd: Int) -> Cells =\n  cells([rows, dim], [bm, bd])', 'fn swiglu_out_cells(rows: Int, dim: Int, bm: Int, bd: Int) -> Cells =\n  cells([k_blocks(rows, bm) * bm, k_blocks(dim, bd) * bd], [bm, bd])'),
    ),
}
