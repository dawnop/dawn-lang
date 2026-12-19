"""Tile-golden mutation anchors for the layernorm family."""

MUTATIONS = {
    'ln-drop-mean': (
        ('scripts/tile-golden/families/layernorm/kernels.dawn', 'fn ln_center(h: Tile[F32], mean: Tile[F32]) -> Tile[F32] !Dev =\n  h - mean', 'fn ln_center(h: Tile[F32], _mean: Tile[F32]) -> Tile[F32] !Dev =\n  h'),
    ),
    'ln-naive-ex2-var': (
        ('scripts/tile-golden/families/layernorm/kernels.dawn', 'fn ln_chunk_m2(h: Tile[F32], mean_k: Tile[F32], _n_k: Tile[F32], k: Idx, block: Int, dim: Int) -> Tile[F32] !Dev = {\n  let diff = ln_var_tail_mask(h - mean_k, k, block, dim)\n  reduce_sum(reshape(diff * diff, [block]), dim = 0)\n}', 'fn ln_chunk_m2(h: Tile[F32], mean_k: Tile[F32], n_k: Tile[F32], _k: Idx, block: Int, _dim: Int) -> Tile[F32] !Dev = {\n  let sum_sq = reduce_sum(reshape(h * h, [block]), dim = 0)\n  sum_sq - n_k * mean_k * mean_k\n}'),
    ),
    'ln-drop-var-tail-mask': (
        ('scripts/tile-golden/families/layernorm/kernels.dawn', 'fn ln_var_tail_mask(diff: Tile[F32], k: Idx, block: Int, dim: Int) -> Tile[F32] !Dev = {\n  let cols = coord(k * idx_const(block), [1, block], 1, 1)\n  select(lt_i(cols, i_const(dim)), diff, full([1, block], f32(0.0)))\n}', 'fn ln_var_tail_mask(diff: Tile[F32], _k: Idx, _block: Int, _dim: Int) -> Tile[F32] !Dev =\n  diff'),
    ),
    'ln-drop-welford-cross-term': (
        ('scripts/tile-golden/families/layernorm/kernels.dawn', 'fn ln_welford_m2_merge(m2_acc: Tile[F32], m2_k: Tile[F32], delta: Tile[F32],\n  n_acc: Tile[F32], n_k: Tile[F32], n_new: Tile[F32]) -> Tile[F32] !Dev =\n  select(gt(n_acc, f_const(F32, f32(0.0))),\n    m2_acc + m2_k + delta * delta * (n_acc * n_k / n_new),\n    m2_k)', 'fn ln_welford_m2_merge(m2_acc: Tile[F32], m2_k: Tile[F32], _delta: Tile[F32],\n  _n_acc: Tile[F32], _n_k: Tile[F32], _n_new: Tile[F32]) -> Tile[F32] !Dev =\n  m2_acc + m2_k'),
    ),
    'ln-div-padded-d': (
        ('scripts/tile-golden/families/layernorm/kernels.dawn', 'fn ln_denom(dim: Int, _out_tile: Int) -> Tile[F32] !Dev =\n  f_const(F32, f32(to_float(dim)))', 'fn ln_denom(_dim: Int, out_tile: Int) -> Tile[F32] !Dev =\n  f_const(F32, f32(to_float(out_tile)))'),
    ),
    'ln-drop-eps': (
        ('scripts/tile-golden/families/layernorm/kernels.dawn', 'fn ln_var_eps(var_t: Tile[F32], eps: Param[F32]) -> Tile[F32] !Dev =\n  var_t + scalar(eps)', 'fn ln_var_eps(var_t: Tile[F32], _eps: Param[F32]) -> Tile[F32] !Dev =\n  var_t'),
    ),
    'ln-drop-gamma': (
        ('scripts/tile-golden/families/layernorm/kernels.dawn', 'fn ln_scale_gamma(norm: Tile[F32], g: Tile[F32]) -> Tile[F32] !Dev =\n  norm * g', 'fn ln_scale_gamma(norm: Tile[F32], _g: Tile[F32]) -> Tile[F32] !Dev =\n  norm'),
    ),
    'ln-drop-beta': (
        ('scripts/tile-golden/families/layernorm/kernels.dawn', 'fn ln_add_beta(scaled: Tile[F32], b: Tile[F32]) -> Tile[F32] !Dev =\n  scaled + b', 'fn ln_add_beta(scaled: Tile[F32], _b: Tile[F32]) -> Tile[F32] !Dev =\n  scaled'),
    ),
    'ln-drop-residual': (
        ('scripts/tile-golden/families/layernorm/kernels.dawn', 'fn ln_residual[D](x: Tile[D], res: Tile[D]) -> Tile[F32] !Dev =\n  x.to(F32) + res.to(F32)', 'fn ln_residual[D](x: Tile[D], _res: Tile[D]) -> Tile[F32] !Dev =\n  x.to(F32)'),
    ),
    'ln-use-rsqrt': (
        ('scripts/tile-golden/families/layernorm/kernels.dawn', 'fn ln_std(var_t: Tile[F32], eps: Param[F32]) -> Tile[F32] !Dev =\n  sqrt(ln_var_eps(var_t, eps))', 'fn ln_std(var_t: Tile[F32], eps: Param[F32]) -> Tile[F32] !Dev =\n  rsqrt(ln_var_eps(var_t, eps))'),
        ('scripts/tile-golden/families/layernorm/kernels.dawn', 'fn ln_div_std(centered: Tile[F32], std: Tile[F32]) -> Tile[F32] !Dev =\n  centered / std', 'fn ln_div_std(centered: Tile[F32], std: Tile[F32]) -> Tile[F32] !Dev =\n  centered * std'),
    ),
    'ln-out-roundup': (
        ('scripts/tile-golden/families/layernorm/kernels.dawn', 'fn ln_out_cells(rows: Int, dim: Int, out_tile: Int) -> Cells =\n  cells([rows, dim], [1, out_tile])', 'fn ln_out_cells(rows: Int, _dim: Int, out_tile: Int) -> Cells =\n  cells([rows, out_tile], [1, out_tile])'),
    ),
}
