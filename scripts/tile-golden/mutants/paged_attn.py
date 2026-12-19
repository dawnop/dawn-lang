"""Tile-golden mutation anchors for the paged_attn family."""

MUTATIONS = {
    'paged-kv-bad-btable-group': (
        ('scripts/tile-golden/families/paged_attn/kernels.dawn', 'fn paged_kv_btable_cells(batch: Int, max_blocks: Int, hkv: Int, num_splits: Int) -> Cells =\n  cells([batch, max_blocks], [1, 1], along = [Grouped(2, hkv * num_splits), Free], squeeze = [0, 1])', 'fn paged_kv_btable_cells(batch: Int, max_blocks: Int, _hkv: Int, num_splits: Int) -> Cells =\n  cells([batch, max_blocks], [1, 1], along = [Grouped(2, num_splits), Free], squeeze = [0, 1])'),
    ),
    'paged-kv-drop-btable': (
        ('scripts/tile-golden/families/paged_attn/kernels.dawn', 'fn paged_kv_phys_page(block_table: Param[I32], logical_page: Idx) -> Tile[I32] !Dev =\n  load_at(block_table, [logical_page])', 'fn paged_kv_phys_page(_block_table: Param[I32], logical_page: Idx) -> Tile[I32] !Dev =\n  idx_as_tile(logical_page)'),
    ),
    'paged-kv-v-reads-k': (
        ('scripts/tile-golden/families/paged_attn/kernels.dawn', 'fn paged_kv_v_slice(k_slice: Tile[I32], num_pages: Int, hkv: Int) -> Tile[I32] !Dev =\n  add_i(k_slice, i_const(num_pages * hkv))', 'fn paged_kv_v_slice(k_slice: Tile[I32], _num_pages: Int, _hkv: Int) -> Tile[I32] !Dev =\n  k_slice'),
    ),
    'paged-kv-wrong-hkv': (
        ('scripts/tile-golden/families/paged_attn/kernels.dawn', 'fn paged_kv_hkv(bhkv_id: Tile[I32], hkv: Int) -> Tile[I32] !Dev =\n  rem_i(bhkv_id, i_const(hkv))', 'fn paged_kv_hkv(_bhkv_id: Tile[I32], _hkv: Int) -> Tile[I32] !Dev =\n  i_const(0)'),
    ),
    'paged-kv-drop-tail-mask': (
        ('scripts/tile-golden/families/paged_attn/kernels.dawn', 'fn paged_kv_tail_mask(scores: Tile[F32], tok_cols: Tile[I32], eff_kv: Tile[I32]) -> Tile[F32] !Dev =\n  select(lt_i(tok_cols, eff_kv), scores, full(tile_shape(scores), f32(-INFINITY)))', 'fn paged_kv_tail_mask(scores: Tile[F32], _tok_cols: Tile[I32], _eff_kv: Tile[I32]) -> Tile[F32] !Dev =\n  scores'),
    ),
    'paged-kv-bad-subblk': (
        ('scripts/tile-golden/families/paged_attn/kernels.dawn', 'fn paged_kv_sub_blk(j: Idx, sub_per_page: Int) -> Idx !Dev =\n  if sub_per_page == 1 { idx_const(0) } else { idx_of(rem_i(idx_as_tile(j), i_const(sub_per_page))) }', 'fn paged_kv_sub_blk(_j: Idx, _sub_per_page: Int) -> Idx !Dev =\n  idx_const(0)'),
    ),
    'paged-kv-drop-empty-guard': (
        ('scripts/tile-golden/families/paged_attn/kernels.dawn', 'fn paged_kv_finalize_o(has_work: Tile[Bool], acc: Tile[F32], l: Tile[F32], bm: Int, d: Int) -> Tile[F32] !Dev = {\n  let safe_l = select(has_work, l, full([bm, 1], f32(1.0)))\n  select(broadcast(has_work, [bm, d]), div(acc, safe_l, approx = true, ftz = true), full([bm, d], f32(0.0)))\n}', 'fn paged_kv_finalize_o(_has_work: Tile[Bool], acc: Tile[F32], l: Tile[F32], _bm: Int, _d: Int) -> Tile[F32] !Dev =\n  div(acc, l, approx = true, ftz = true)'),
    ),
    'paged-kv-ignore-seq-len': (
        ('scripts/tile-golden/families/paged_attn/kernels.dawn', 'fn paged_kv_effective_len(seq_lens: Param[I32], _max_kv: Int) -> Tile[I32] !Dev =\n  load_cell(seq_lens)', 'fn paged_kv_effective_len(_seq_lens: Param[I32], max_kv: Int) -> Tile[I32] !Dev =\n  i_const(max_kv)'),
    ),
    'paged-kv-drop-log2e': (
        ('scripts/tile-golden/families/paged_attn/kernels.dawn', 'fn paged_kv_log2_scale(eff_scale: Float) -> Tile[F32] !Dev =\n  f_const(F32, f32(eff_scale * 1.4426950408889634))', 'fn paged_kv_log2_scale(eff_scale: Float) -> Tile[F32] !Dev =\n  f_const(F32, f32(eff_scale))'),
    ),
}
