# GPU N11：PagedAttention 分页 Split-KV GQA Decode 核与三卡契约

> 状态：**current**。本文承接 [GPU N8：FlashDecoding / Split-KV GQA Decode Attention 核与三卡契约](gpu-n8-split-kv-decode-design.md)，定义面向生产推理服务的虚拟化分页 KV Cache 解码核 `paged_split_kv_part_record`（6 参 `trace6`）、对 N8 Stage 2 `split_kv_combine_record` 的零改动复用、统一分页池布局、独立 FP64 宿主数值契约、全部先红负控与三卡冷 L2 有效带宽对账口径。

## 1. 目标与零后端改动边界

N8 已交付连续 KV 缓冲的两阶段 Split-KV GQA 解码核。生产 LLM 推理服务（vLLM / FlashInfer 范式）进一步要求每个请求拥有独立的动态上下文长度 `seq_lens[b]`、按固定页宽 `page_size` 分配的非连续物理页表 `block_table[b, logical_page]` 以及跨请求前缀物理页零拷贝共享。

N11 在**零修改 `packages/tileir/`、`std/gpu.dawn`、`std/narrow.dawn`、`runtime/c/` 与 `.github/workflows/*.yml`** 的前提下，交付两阶段分页 Split-KV GQA 解码核：

- **Stage 1（`paged_split_kv_part_record`，6 参数 `trace6`）**：`(q, kv_pool, block_table, seq_lens, o_part, lse_part)`；
- **Stage 2（零改动复用 N8 `split_kv_combine_record`，3 参数 `trace3`）**：`(o_part, lse_part, o)`，与 N8 共享逐字节同构的 `O_part`（F32）与 Base-2 `LSE_part`（F32）中间缓冲格式；
- **便捷组合入口（`paged_split_kv_decode_record`）**：一次返回 `(part_prog, combine_prog)` 两阶段核对。

库层复用 `SplitKvElem[D]`（保留 `BF16` 与 `F16` 输入及 `F32`/`BF16`/`F16` 输出抽象）；对外面向读者的前端、站点与文档示例遵循 `BF16` 呈现约定。既有 N1 至 N10 全部 golden 与设备台账保持逐字节不动。

## 2. 统一分页池布局与地址推导

采用与 vLLM / FlashInfer 零转置同构的统一分页池布局：

- **`Q`**：逻辑 `[B, H_q, 1, D]` 行主序，物理逐字节等价于 3D `[B * H_kv, g, D]`（`g = H_q / H_kv`），经 `Grouped(2, S)` 映射到网格 `[ceil_div(g, bm), 1, B * H_kv * S]`，将同组 `g` 个查询头打包进 `bm = 16` 的 Tensor Core MMA M 维；
- **`kv_pool`**：逻辑 5D `[2, num_pages, H_kv, page_size, D]`（平面 0 为 K 池，平面 1 为 V 池），物理逐字节等价于 3D `[2 * num_pages * H_kv, page_size, D]`，声明为 `cells([2 * num_pages * H_kv, page_size, D], [1, bk, D], along = [Free, Free, Axis(1)], squeeze = [0])`；
- **`block_table`**：2D `[B, max_blocks]`（`I32`），声明为 `cells([B, max_blocks], [1, 1], along = [Grouped(2, H_kv * S), Free], squeeze = [0, 1])`，按 `load_at(block_table, [logical_page])` 返回 rank-0 `Tile[I32]` 物理页号；
- **`seq_lens`**：1D `[B]`（`I32`），声明为 `cells([B], [1], along = [Grouped(2, H_kv * S)], squeeze = [0])`，按 `load_cell(seq_lens)` 返回每请求独立的有效上下文长度 `1 <= seq_lens[b] <= max_blocks * page_size`；
- **`O_part` / `LSE_part` / `O`**：与 N8 完全一致（`O_part: [B * H_kv * S, g, D]` F32，`LSE_part: [B * H_kv * S, g, 1]` F32，`O: [B * H_kv, g, D]` `out_dt`）。

在 Stage 1 内，对网格点 `(bid0, 0, bid2)`：

1. 令 `bhkv_id = bid2 / S`，`split_id = bid2 % S`，`h_kv = bhkv_id % H_kv`；
2. 读 `eff_kv = load_cell(seq_lens)`，计算 `total_blocks = ceil_div(eff_kv, bk)`、`blocks_per_split = ceil_div(total_blocks, S)`、`blk_start = min(split_id * blocks_per_split, total_blocks)` 与 `blk_end = min(blk_start + blocks_per_split, total_blocks)`；
3. 设 `sub_per_page = page_size / bk`（`page_size in {16, 32, 64, 128}` 且 `bk` 整除 `page_size`），遍历逻辑 KV 块 `j in d_range(idx_of(blk_start), idx_of(blk_end))`：
   - `logical_page = j / sub_per_page`，`sub_blk = j % sub_per_page`（`sub_per_page == 1` 时编译期折叠为 `j` 与 `0`）；
   - `phys_page = load_at(block_table, [logical_page])`；
   - `k_slice = phys_page * H_kv + h_kv`，`v_slice = k_slice + num_pages * H_kv`；
   - 通过 `idx_of(k_slice)` 与 `idx_of(v_slice)` 驱动 3D `PartitionView` 执行 `load_at(kv_pool, [idx_of(slice), sub_blk])`（64 位步长防字节偏移溢出，Hopper/Blackwell 自动映射硬件 TMA）；
   - 计算 `raw = mma(tq, tk.transpose(), 0.0)`、`scores = raw * (scale * log2(e))`，并以 `lt_i(coord(j * bk, [bm, bk], 1, 1), eff_kv)` 屏蔽半满尾页的无效槽位为 `-INFINITY`，随后执行与 N8 相同的在线 Base-2 Softmax 更新；
4. **纯整数空分片防 NaN 守卫**：沿用 N8 加固后的纯整数判定 `has_work = broadcast(lt_i(blk_start, blk_end), [bm, 1])`（绝不使用会在毒化输入上吞掉 `NaN` 的浮点 `gt(l, 0.0)`），空分片写回 `O_part = 0.0` 与 `LSE_part = -INFINITY`。

## 3. 公开 API 与录制期合法域

工厂驻留 `scripts/tile-golden/families/paged_attn/kernels.dawn`（经 L0-b 按家族独立源码机制登记于 `scripts/tile-gpu-diff/families.json`，保持 `scripts/tile-golden/kernels.dawn` 零改动）：

```dawn
pub type PagedSplitKvShape = {
  batch: Int,
  hq: Int,
  hkv: Int,
  num_pages: Int,
  max_blocks: Int,
  page_size: Int,
  d: Int,
  num_splits: Int,
}

pub type PagedSplitKvPlan = {
  bm: Int,
  bk: Int,
  part_hints: ByArch[EntryHints],
  combine_hints: ByArch[EntryHints],
}
```

录制期静态拒绝：`batch/hq/hkv/num_pages/max_blocks/num_splits <= 0`、`hq % hkv != 0`、`page_size` 不在 `{16, 32, 64, 128}`、`d` 不在 `{64, 128}`、`bm` 非 `[16, 64]` 内 2 的幂、`bk` 非 `[16, 64]` 内 2 的幂或 `page_size % bk != 0`、非正或非有限 `scale`、静态索引溢出 `I32`，以及 `SplitKvElem` 编译期拒绝 `F32`/`I32` 等非支持输入格式。默认计划：`bm = 16`、`bk = min(page_size, 64)`，`Sm90` 附 `occupancy(2)`，`Sm100`/`Sm86`/`Generic` 无 hints（沿用 N8 在 Blackwell 上确认的 `occ=2` 屏障安全结论）。

## 4. 独立 FP64 宿主数值契约与先红负控

`scripts/tile-gpu-diff/paged_attn_diff.dawn` 独立于工厂与 `tileref` 在 FP64 中从实际上传的量化位模式按 `block_table` 与 `seq_lens` 解码分页 KV 池计算参考，验证：

- **乱序物理页与物理页置换不变性**：同一逻辑序列施加随机物理页置换后，与顺序映射输出逐位一致；
- **同批次变长 `seq_lens` 与极端空分片**：如 `seq_lens = [1, 17]` 配 `S = 8`（7/8 与 6/8 空分片）、半满尾页填充大毒值 `10.0` 仍零污染、零 NaN；
- **跨请求前缀物理页零拷贝共享**：多请求共享前 `k` 个物理页后分叉各自后缀页，且 `kv_pool`/`block_table`/`seq_lens` 只读未改；
- **`page_size in {16, 32, 64, 128}`（含 `page_size = 128, bk = 64` 页内双子块 `sub_per_page = 2`）、超宽 MQA `g = 32 > bm = 16`、`S = 1` 对 `S = K` 跨分片不变性**及哨兵零越界；
- **先红负控**：静态类型与非法域拒绝 `paged-kv-type-rejections`、网格分组拒绝 `paged-kv-bad-btable-group`，以及 8 项设备级可杀变异体 `paged-kv-drop-btable`、`paged-kv-v-reads-k`、`paged-kv-wrong-hkv`、`paged-kv-drop-tail-mask`、`paged-kv-bad-subblk`、`paged-kv-drop-empty-guard`、`paged-kv-ignore-seq-len`、`paged-kv-drop-log2e`（全部在目标卡 0 SKIP 硬红并保持对应绿对照 PASS）。

## 5. 冷 L2 有效带宽对账口径与三卡实测台账

`scripts/paged-attn-bench/`（位于 `TILE_PATHS` 之外）采用与 N8 相同的最小理论流量有效带宽口径：

- `bytes_min = elem_bytes(in_dt) * sum_b (H_q * D + 2 * H_kv * seq_lens[b] * D) + elem_bytes(out_dt) * B * H_q * D`（不计中间 `O_part`/`LSE_part` 与页表重读）；
- 每次采样前清空 `2 * L2_cache_size`，单对 `cudaEvent` 串包 Stage 1 + Stage 2，15 轮交错配对中位数对比 PyTorch 连续化 SDPA（`enable_gqa=True`）及 Dawn N8 连续缓冲 `split_kv_decode_record`，直接量化分页间接寻址开销。

三卡按家族增量录账（`scripts/tile-gpu-diff/ledgers/<arch>/paged_attn.txt`，`af653482832a`，`tileiras 13.5.37`）与冷 L2 实测汇总如下。实测同时表明：`page_size >= 32`（`bk in {32, 64}`）在三卡均严格守住 `LOCAL_SIZE_BYTES = 0` 且相对连续 N8 几乎零开销（混合变长批上反超 N8 与 PyTorch）；而 `page_size = 16`（`bk = 16`）在 `tileiras 13.5.37` 下会在三卡产生约 `1 KiB` 局部溢出（`sm_100`: `1032 B`、`sm_90`: `1008 B`、`sm_86`: `1056 B`），生产部署建议优先选用 `page_size in {32, 64}`：

| 架构 | 驱动 / 台账摘要 | `LOCAL_SIZE_BYTES = 0`（`p>=32` / `p=16`） | 峰值有效带宽（零溢出配置） | 混合变长批 `b16_varlen_p32`（相对 N8 / PyTorch） | `kv=32768, p=64` 相对 N8 |
|---|---|---|---|---|---|
| `sm_100` (B200) | `580.159.04` / `pass` (`exact=11 tolerance=16`) | `6/6` 为 0 / `1032 B` | `2221.8 GB/s` (`b1_kv32k_p64`) | `1295.7 GB/s` (`1.10x` N8 / `0.68x` PT) | `0.93x` (`60.42 us` vs `56.32 us`) |
| `sm_90` (H200) | `580.95.05` / `pass` (`exact=11 tolerance=16`) | `6/6` 为 0 / `1008 B` | `3179.1 GB/s` (`b8_kv8k_p32`, `0.99x` N8) | `1907.3 GB/s` (`1.36x` N8 / `1.38x` PT) | `0.95x` (`58.30 us` vs `55.68 us`) |
| `sm_86` (RTX 3080) | `617.42` / `pass` (`exact=11 tolerance=16`) | `6/6` 为 0 / `1056 B` | `792.4 GB/s` (`b8_kv8k_p32`, `3.43x` N8) | `669.5 GB/s` (`2.15x` N8 / `1773x` PT) | `0.98x` (`2667.52 us` vs `2626.56 us`) |

## 6. 不做的事项与理由

- **不支持 `page_size = 1` 逐 token 离散页**：无法构成 `bk >= 16` 连续 Tensor Core 块，生产部署普遍采用 `page_size >= 16`。
- **不新增 `trace7` 拆分 `k_pool`/`v_pool`**：统一 `kv_pool: [2, num_pages, H_kv, page_size, D]` 本身是 vLLM 标准布局，零后端与零 `std/gpu.dawn` 改动。
- **不含 Paged Prefill、KV 写入核（`reshape_and_cache`）与 FP8 KV 量化解码**：保持单刀聚焦 Decode 阶段；FP8 留待 N12 统一建立双卡体系后再延伸。
- **不改动既有 N1 至 N10 任何 golden 与前端 `BF16` 呈现边界**。
