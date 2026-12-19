"""Tile-golden mutation anchors for the f16gemm family."""

MUTATIONS = {
    'f16gemm-acc-f16': (
        ('scripts/tile-golden/kernels.dawn', 'fn gemm_mma(a: Tile[F16], b: Tile[F16], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b, acc)', 'fn gemm_mma(a: Tile[F16], b: Tile[F16], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b, acc.to(F16)).to(F32)'),
    ),
    'f16gemm-k-floor': (
        ('scripts/tile-golden/kernels.dawn', 'for k in d_range(0, k_blocks(shape.k, cfg.tk)) { acc = gemm_mma', 'for k in d_range(0, shape.k / cfg.tk) { acc = gemm_mma'),
    ),
    'f16gemm-bias-after-convert': (
        ('scripts/tile-golden/kernels.dawn', '  max(acc + load_at(bias, [idx_const(0)]), f_const(F32, f32(0.0))).to(BF16)', '  max(acc.to(BF16) + load_at(bias, [idx_const(0)]).to(BF16), f_const(F32, f32(0.0)).to(BF16))'),
    ),
    'f16gemm-relu-before-bias': (
        ('scripts/tile-golden/kernels.dawn', '  max(acc + load_at(bias, [idx_const(0)]), f_const(F32, f32(0.0))).to(BF16)', '  (max(acc, f_const(F32, f32(0.0))) + load_at(bias, [idx_const(0)])).to(BF16)'),
    ),
    'f16gemm-scale-dropped': (
        ('scripts/tile-golden/kernels.dawn', 'fn gemm_scale(acc: Tile[F32], alpha: Param[F32]) -> Tile[F32] !Dev = acc * scalar(alpha)', 'fn gemm_scale(acc: Tile[F32], alpha: Param[F32]) -> Tile[F32] !Dev = acc'),
    ),
    'f16gemm-no-pad': (
        ('scripts/tile-golden/kernels.dawn', '  let (p, _e) = trace4(name,\n    In(dt, cells([shape.m, shape.k], [c.tm, c.tk], along = [Axis(0), Free])),\n    In(dt, cells([shape.k, shape.n], [c.tk, c.tn], along = [Free, Axis(1)])),\n    extra,', '  let (p, _e) = trace4(name,\n    In(dt, cells([shape.m, shape.k], [c.tm, c.tk], pad = NoPadding, along = [Axis(0), Free])),\n    In(dt, cells([shape.k, shape.n], [c.tk, c.tn], pad = NoPadding, along = [Free, Axis(1)])),\n    extra,'),
    ),
    'f16gemm-out-roundup': (
        ('scripts/tile-golden/kernels.dawn', '    Out(out, cells([shape.m, shape.n], [c.tm, c.tn])),\n    (a, b, x, o) =>', '    Out(out, cells([(shape.m + c.tm - 1) / c.tm * c.tm, (shape.n + c.tn - 1) / c.tn * c.tn], [c.tm, c.tn])),\n    (a, b, x, o) =>'),
    ),
    'f16gemm-bias-short': (
        ('scripts/tile-golden/kernels.dawn', 'fn gemm_bias_arg(shape: MmShape, tn: Int) -> Arg[F32] = In(F32, cells([1, shape.n], [1, tn], along = [Free, Axis(1)]))', 'fn gemm_bias_arg(shape: MmShape, tn: Int) -> Arg[F32] = In(F32, cells([1, shape.n - 1], [1, tn], along = [Free, Axis(1)]))'),
    ),
}
