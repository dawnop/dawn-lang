"""Tile-golden mutation anchors for the f32gemm family."""

MUTATIONS = {
    'f32gemm-narrow-a': (
        ('scripts/tile-golden/kernels.dawn', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b, acc)', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a.to(TF32).to(F32), b, acc)'),
    ),
    'f32gemm-narrow-b': (
        ('scripts/tile-golden/kernels.dawn', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b, acc)', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b.to(TF32).to(F32), acc)'),
    ),
    'f32gemm-narrow-both': (
        ('scripts/tile-golden/kernels.dawn', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b, acc)', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a.to(TF32).to(F32), b.to(TF32).to(F32), acc)'),
    ),
    'f32gemm-carry-narrowed': (
        ('scripts/tile-golden/kernels.dawn', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b, acc)', 'fn gemm_mma(a: Tile[F32], b: Tile[F32], acc: Tile[F32]) -> Tile[F32] !Dev = mma(a, b, acc.to(TF32).to(F32))'),
    ),
    'f32gemm-carry-zeroed': (
        ('scripts/tile-golden/kernels.dawn', 'k_blocks(shape.k, cfg.tk)) { acc = gemm_mma(load_at(a, [k]), load_at(b, [k]), acc) }', 'k_blocks(shape.k, cfg.tk)) { acc = gemm_mma(load_at(a, [k]), load_at(b, [k]), gemm_zero(dt, [cfg.tm, cfg.tn])) }'),
    ),
}
