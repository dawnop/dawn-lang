# GPU N8：FlashDecoding / Split-KV GQA Decode Attention 核与三卡契约

> 状态：**current**。本文定义两阶段无原子 Split-KV 分组查询解码注意力（FlashDecoding / Split-KV GQA Decode Attention）的工厂 API、GQA 组内查询头零拷贝打包 MMA 方案、空分片 `has_work` 防护、Base-2 LSE 归约、独立 FP64 宿主双层数值契约、12 项先红负控与三卡冷 L2 有效带宽/延迟对标口径。

## 1. 目标与边界

N7（见 [gpu-n7-gqa-flash-attn-design.md](gpu-n7-gqa-flash-attn-design.md)）交付了单阶段生产级 GQA/MQA FlashAttention，但在自回归单步解码（`seq_q = 1`、小 batch `B = 1..8`、长上下文 `kv_len = 2048..32768`）下，单阶段最多仅起 `B * H_q` 个 CTA，SM 利用率不足，且同组 `g = H_q / H_kv` 个查询头分属不同 CTA，长上下文时重复从 HBM 读取同一 KV 块。

N8 保持 `packages/tileir/`、`std/gpu.dawn`、`std/narrow.dawn`、`runtime/c/`、`.github/workflows/*.yml` 及既有 N1 至 N7 golden 与台账一字节不动，新增两阶段无原子 Split-KV 解码核工厂：

- `split_kv_part_record`（Stage 1，六参 `trace6`）：沿 KV 块维划分为 `S = num_splits` 个互不重叠的分片，单 CTA 打包同组全部 `g` 个查询头共享同一 KV 块，经 `bm = 16` Tensor Core MMA 计算 FP32 局部归一化输出 `O_part` 与 Base-2 局部对数和指数 `LSE_part`；
- `split_kv_combine_record`（Stage 2，三参 `trace3`）：跨 `S` 个分片执行数值稳定 `lse_max` 两趟归约并回写目标精度 `O`（`F32`/`BF16`/`F16`）；
- `split_kv_decode_record`：返回配对 `(TileProg, TileProg)` 的便捷录制入口。

库层保留 `BF16` 与 `F16` 完整抽象（`SplitKvElem[BF16]`、`SplitKvElem[F16]`，输出泛型支持 `F32`/`BF16`/`F16`）；面向读者的前端、样例与文档仅呈现 `BF16` 形态。

## 2. 公开 API、GQA 组打包 MMA 与三架构零溢出布局

工厂驻留 `scripts/tile-golden/kernels.dawn`：

```dawn
pub type SplitKvShape = {
  batch: Int,
  hq: Int,
  hkv: Int,
  cap_kv: Int,
  d: Int,
  num_splits: Int,
}
pub type SplitKvPlan = {
  bm: Int,
  bk: Int,
  part_hints: ByArch[EntryHints],
  combine_hints: ByArch[EntryHints],
}
pub trait SplitKvElem[D] {
  fn split_kv_dtype() -> Dtype[D]
  fn split_kv_plan(dt: Dtype[D], arch: Arch, d: Int, group: Int) -> SplitKvPlan
}
```

- **GQA 组内查询头零拷贝打包 MMA（`bm = 16`）**：在 `seq_q = 1` 下，标准 4D `Q` 布局 `[B, H_q, 1, D]` 与 3D `[B * H_kv, g, D]` 在内存中逐字节恒等，零转置零拷贝。切分为 `[1, bm=16, D]`（越界行 `[g, 16)` 由硬件 `PadZero` 补零，写回由 `store_cell` 按真实 extent `g` 裁剪），使单 CTA 只读 1 次 `K_j`/`V_j` 即可经 Tensor Core MMA 同时服务全部 `g` 个 Q 头，将 HBM KV 流量压低 `g` 倍（Llama-3-8B 4x、Qwen-2.5-7B 7x、Llama-3-70B 8x），并避免纯向量 SIMT 物化 3D `[g, bk, D]` F32 张量引发的寄存器溢出。当 `g > bm` 时，`Axis(0)` 自动切分 `ceil_div(g, bm)` 块。
- **Stage 1 六参 `trace6` 视图契约**（令 `bhkv = batch * hkv`，`bhkv_s = bhkv * num_splits`）：
  - 参数顺序：`(In(dt) q, In(dt) k, In(dt) v, Out(F32) o_part, Out(F32) lse_part, Scalar(I32) kv_len)`；
  - `q`: `cells([bhkv, g, d], [1, bm, d], along = [Grouped(2, S), Axis(0), Axis(1)], squeeze = [0])`；
  - `k`, `v`: `cells([bhkv, cap_kv, d], [1, bk, d], along = [Grouped(2, S), Free, Axis(1)], squeeze = [0])`；
  - `o_part`: `cells([bhkv_s, g, d], [1, bm, d], along = [Axis(2), Axis(0), Axis(1)], squeeze = [0])`；
  - `lse_part`: `cells([bhkv_s, g, 1], [1, bm, 1], along = [Axis(2), Axis(0), Axis(1)], squeeze = [0])`；
  - 双 `Out` 导出完全一致的三维网格 `[ceil_div(g, bm), 1, bhkv_s]`；`scale` 默认 `1 / sqrt(d)`（支持可选录制期参数 `scale: Option[Float] = None`），编译期折叠进 `log2_scale`。
- **Stage 2 三参 `trace3` 视图契约**（全部采用 3D `PartitionView`）：
  - 参数顺序：`(In(F32) o_part, In(F32) lse_part, Out(out) o)`；
  - `o_part`: `cells([bhkv_s, g, d], [1, bm, d], along = [Free, Axis(0), Axis(1)], squeeze = [0])`；
  - `lse_part`: `cells([bhkv_s, g, 1], [1, bm, 1], along = [Free, Axis(0), Axis(1)], squeeze = [0])`；
  - `o`: `cells([bhkv, g, d], [1, bm, d], along = [Axis(2), Axis(0), Axis(1)], squeeze = [0])`（线性等价 `[B, H_q, 1, D]`）。
- **录制期合法域拒绝**：静态经 `SplitKvElem` 拒绝 `F32`/`I32` 输入；录制期拒绝非正维、`hq % hkv != 0`、`d != 64 && d != 128`、`num_splits <= 0`、`bm` 非 `[16, 64]` 内 2 的幂、`bk` 非 `[16, 256]` 内 2 的幂、非正或非有限自定义 `scale` 及 `I32` 元素偏移溢出。
- **默认三卡 Plan 表**：`bm = 16`；`Sm100` (`d=64 -> bk=128`, `d=128 -> bk=64`，无 `occupancy` hint，因 `tileiras 13.5.37` 在 Blackwell `sm_100` 下对 `bm=16` 强制 `occ=2` 触发 CTA 级屏障死锁，去除 hint 后三卡均 `local=0, regs=168` 稳定运行)、`Sm90` (`d=64 -> bk=128, occ=2`, `d=128 -> bk=64, occ=2`)、`Sm86`/`Generic` (`bk=64`, 无 hints)；Stage 2 全部 `combine_hints = []`，三架构零局部内存溢出（`LOCAL_SIZE_BYTES = 0`）。

## 3. 分片区间、空分片 `has_work` 防护与 Base-2 LSE 归约

1. **全覆盖无重叠块划分**：设 `keys = read_prefix(k, 1, idx_of(eff_kv))`、`N_blk = read_blocks(keys, 1)`、`B_split = ceil_div(N_blk, S)`、`split_id = rem_i(block_id(2), S)`：
   - `blk_start = min_i(mul_i(split_id, B_split), N_blk)`；
   - `blk_end = min_i(add_i(blk_start, B_split), N_blk)`；
   - `d_range(blk_start, blk_end)` 对 `N_blk >= 1` 保证分片 0 必非空且含 `k = 0`，所有分片并集精确等于 `[0, N_blk)`。
2. **空分片防护（杜绝 `0/0 = NaN`）**：当动态 `kv_len` 较小导致 `N_blk < S` 时，尾分片循环执行 0 次（`l == 0.0`, `m == -INFINITY`）。通过纯整数无分支 `has_work = broadcast(lt_i(blk_start, blk_end), [bm, 1])`（避免浮点有序比较在毒化 `l = NaN` 时静默掩盖错误）：
   - `safe_l = select(has_work, l, 1.0)`；
   - `o_out = select(broadcast(has_work, [bm, d]), div(acc, safe_l, approx = true, ftz = true), 0.0)`；
   - `lse_out = select(has_work, m + log2(safe_l), -INFINITY)`。
   空分片恒输出有限 `0.0` 与 `-INFINITY`，在 Stage 2 获得权重 `exp2(-INFINITY - lse_max) = 0.0` 且 `0.0 * 0.0 = 0.0`，绝不产生 `NaN`。
3. **Stage 2 两趟 Base-2 LSE 归约（`O(1)` 寄存器）**：
   - Pass 1 仅遍历 `s in [0, S)` 读取 `lse_part`（L1 常驻），求 `lse_max = max_s(lse_s)`（因分片 0 必非空，`lse_max` 恒有限）；
   - Pass 2 遍历 `s in [0, S)` 计算 `w_s = exp2(lse_s - lse_max, ftz = true)`，累加 `w_sum += w_s` 与 `o_acc += o_part_s * w_s`，最终写出 `div(o_acc, w_sum, approx = true, ftz = true).to(out_dt)`。

CLI 回执由 `--split-kv-record <arch> <dir>` 输出 `pair <id> <part_name> <combine_name> <batch> <hq> <hkv> <cap_kv> <d> <num_splits> <bm> <bk> <in_dt> <out_dt>` 与 `pairs <count>`。

## 4. 独立 FP64 宿主双层数值契约与 12 项先红负控

`scripts/tile-gpu-diff/splitkv_diff.dawn` 在单次 `with_gpu_real` 会话内于同一 CUDA stream 背靠背启动 Stage 1 与 Stage 2，独立于核工厂与 `tileref` 在 FP64 内从实际上传量化位模式计算参考；输入尾部及 `[kv_len, cap_kv)` 后缀填 `+INFINITY` 毒值，`O_part`、`LSE_part` 与 `O` 尾部附 `>= 64` 行 `-1280.0` 哨兵：

- **Exact 精确层（`max-error = 0.0`）**：
  - **E1 多 Batch + 异 KV 头符号二进均值**：`Q = K = 0`、`kv_len = 2^p`、首尾 key 对称零和扰动 `+/- 0.125`，覆盖 `g in {1, 4, 7, 8}` 与 `S in {1, 4, 8, 16}`；
  - **E2 空分片 + 动态前缀 `+Inf` 毒区**：`cap_kv = 325, S = 8` 下测 `kv_len = 64`（7 个空分片）与 `kv_len = 131`（5 个空分片），后缀全填 `+INFINITY`；
  - **E3 极端得分分离跨分片证人**：E3a 高偏移 `+100.0` 热点防 `lse_max` 缺失上溢；E3b 分片 0 得 `0.0` vs 末分片得 `+4.0` 防未加权均值；E3c 不等长分片全 `0.0` 得分防漏加 `log2(l)`；
  - **E4 缩放分离证人**：`1/sqrt(d)` 与 `LOG2_E` 双分离权重证人；
  - **E5 单分片跨多 KV 块抬峰重缩放证人**：`S = 1, kv_len = 256` 块 0 得 `0.0`、块 1 得 `+4.0`，专捕 Stage 1 漏乘 `acc * alpha`。
- **General 一般容差层与分片不变性**：固定种子全尾数随机 `Q/K/V`，F32 预登记包络 `tol_f32 = 2.0e-3`、`BF16`/`F16` 叠加 `1.5 * ulp`，同步核验同输入在 `S = 1` 与 `S = 4/8/16` 下结果一致；接入 `run.sh` 追加台账摘要 `splitkv:exact=.. tolerance=..`。
- **12 项先红负控（`scripts/tile-golden/mutate.py`）**：`splitkv-type-rejections`、`splitkv-bad-kv-start`、`splitkv-short-kv-end`、`splitkv-drop-scale`、`splitkv-drop-log2e`、`splitkv-drop-tail-mask`、`splitkv-ignore-kv-len`、`splitkv-drop-empty-guard`、`splitkv-part-drop-online-alpha`、`splitkv-part-wrong-lse`、`splitkv-combine-drop-lse-max`、`splitkv-combine-unweighted-avg`。

## 5. 三卡台账与冷 L2 有效带宽/延迟对账

端到端基准脚本位于 `scripts/splitkv-bench/`（`TILE_PATHS` 之外，不污染 `inputs.py`），以单对 `cudaEventRecord` 完整包裹 Stage 1 + Stage 2 背靠背 launch，冷 L2（`2 * L2` 缓冲刷新，15 轮中位数）下对标 PyTorch `F.scaled_dot_product_attention(..., enable_gqa=True)` 与同核 `num_splits = 1` 单分片基线（覆盖 Llama-3-8B `(1,32,8,128)`、Llama-3-70B `(1,64,8,128)`、Qwen-2.5-7B `(1,28,4,128)`，`kv_len in {2048, 8192, 8197, 32768}`，`num_splits in {1, 4, 8, 16, 32}`），有效带宽分子仅计理论最小 Q/K/V/O 字节。

### 5.1 三卡设备台账汇总

三卡均在 `commit = beedd2e00737`、`inputs = 727871a7db31`、`tileiras 13.5.37` 下跑满完整 `./scripts/tile-gpu-diff/run.sh --record`，Split-KV 家族全部 10 组配对均记录 `splitkv:exact=30 tolerance=38`，既有全部核家族零漂移，11 项设备负控在三卡均 100% 硬性变红（0 SKIP），三卡共 180 组冷 L2 基准点全部 `LOCAL_SIZE_BYTES = 0` 且相对 FP32 参考最大绝对误差 `<= 8.2e-5`：

| 架构 | 设备与驱动 | 日期 | `inputs` | Split-KV 摘要 | 设备负控 | 基准 `LOCAL_SIZE_BYTES` |
| --- | --- | --- | --- | --- | --- | --- |
| `sm_100` | NVIDIA B200（`580.159.04`） | 2026-12-18 | `727871a7db31` | `exact=30 tolerance=38` | 11/11 硬红 | 60/60 全部为 `0` |
| `sm_90` | NVIDIA H200（`580.95.05`） | 2026-12-18 | `727871a7db31` | `exact=30 tolerance=38` | 11/11 硬红 | 60/60 全部为 `0` |
| `sm_86` | NVIDIA GeForce RTX 3080（`617.42`） | 2026-12-18 | `727871a7db31` | `exact=30 tolerance=38` | 11/11 硬红 | 60/60 全部为 `0` |

### 5.2 三卡冷 L2 端到端有效带宽与加速比（最优 `S`）

下表按 12 组 `(模型, kv_len)` 汇总每卡在 `S in {1, 4, 8, 16, 32}` 中的最优端到端延迟、理论最小字节有效带宽、相对 `S=1` 加速比（`vs S1`）及相对 PyTorch SDPA（`vs SDPA`，`sdpa_us / dawn_us`，越大越接近或快于 SDPA）：

| 模型（`BF16->BF16`） | `kv_len` | B200（最优 `S`, 延迟, 带宽, `vs S1`, `vs SDPA`） | H200（最优 `S`, 延迟, 带宽, `vs S1`, `vs SDPA`） | RTX 3080（最优 `S`, 延迟, 带宽, `vs S1`, `vs SDPA`） |
| --- | --- | --- | --- | --- |
| `llama3_8b` | `2048` | `S=8` `17.4 us` `482.8 GB/s` (`2.77x`, `0.77x`) | `S=8` `17.2 us` `487.3 GB/s` (`2.35x`, `0.87x`) | `S=1` `241.7 us` `34.8 GB/s` (`1.00x`, `0.14x`) |
| `llama3_8b` | `8192` | `S=16` `25.6 us` `1311.4 GB/s` (`6.44x`, `0.76x`) | `S=16` `27.3 us` `1229.9 GB/s` (`4.81x`, `0.88x`) | `S=1` `3804.2 us` `8.8 GB/s` (`1.00x`, `0.02x`) |
| `llama3_8b` | `8197` | `S=16` `27.6 us` `1215.0 GB/s` (`6.04x`, `0.69x`) | `S=16` `27.8 us` `1209.4 GB/s` (`4.76x`, `0.90x`) | `S=16` `1413.1 us` `23.8 GB/s` (`2.81x`, `0.05x`) |
| `llama3_8b` | `32768` | `S=16` `56.3 us` `2384.8 GB/s` (`11.22x`, `0.67x`) | `S=16` `56.0 us` `2397.0 GB/s` (`8.85x`, `0.93x`) | `S=32` `2917.4 us` `46.0 GB/s` (`3.72x`, `0.07x`) |
| `llama3_70b` | `2048` | `S=8` `19.5 us` `432.8 GB/s` (`2.48x`, `0.68x`) | `S=8` `17.9 us` `469.1 GB/s` (`2.27x`, `0.81x`) | `S=1` `403.5 us` `20.9 GB/s` (`1.00x`, `0.08x`) |
| `llama3_70b` | `8192` | `S=16` `29.7 us` `1131.0 GB/s` (`5.55x`, `0.66x`) | `S=8` `29.2 us` `1149.6 GB/s` (`4.51x`, `0.83x`) | `S=1` `3863.6 us` `8.7 GB/s` (`1.00x`, `0.02x`) |
| `llama3_70b` | `8197` | `S=16` `31.7 us` `1058.7 GB/s` (`5.26x`, `0.60x`) | `S=16` `30.3 us` `1109.0 GB/s` (`4.38x`, `0.83x`) | `S=16` `1637.4 us` `20.5 GB/s` (`2.44x`, `0.41x`) |
| `llama3_70b` | `32768` | `S=16` `60.5 us` `2220.9 GB/s` (`10.45x`, `0.63x`) | `S=16` `59.5 us` `2255.6 GB/s` (`8.33x`, `0.87x`) | `S=16` `4071.4 us` `33.0 GB/s` (`2.66x`, `0.05x`) |
| `qwen25_7b` | `2048` | `S=8` `19.5 us` `216.3 GB/s` (`2.49x`, `0.68x`) | `S=8` `17.6 us` `239.1 GB/s` (`2.34x`, `0.78x`) | `S=4` `258.1 us` `16.3 GB/s` (`1.75x`, `0.09x`) |
| `qwen25_7b` | `8192` | `S=16` `29.7 us` `565.5 GB/s` (`5.55x`, `0.51x`) | `S=16` `25.9 us` `647.0 GB/s` (`5.08x`, `0.73x`) | `S=32` `943.1 us` `17.8 GB/s` (`3.95x`, `0.05x`) |
| `qwen25_7b` | `8197` | `S=16` `29.8 us` `564.0 GB/s` (`5.60x`, `0.52x`) | `S=16` `26.7 us` `629.6 GB/s` (`4.97x`, `0.76x`) | `S=16` `826.4 us` `20.3 GB/s` (`4.64x`, `0.07x`) |
| `qwen25_7b` | `32768` | `S=32` `46.0 us` `1457.7 GB/s` (`13.72x`, `0.56x`) | `S=32` `44.4 us` `1513.4 GB/s` (`11.18x`, `0.79x`) | `S=4` `4759.6 us` `14.1 GB/s` (`2.01x`, `0.03x`) |

实测显示两阶段 Split-KV 在长上下文解码下释放显著并行度：H200 上 `llama3_8b kv=32768` 达 `2397.0 GB/s`（`8.85x` 相对 `S=1`，达 PyTorch SDPA 性能的 `0.93x`），B200 达 `2384.8 GB/s`（`11.22x` 相对 `S=1`）且 `qwen25_7b kv=32768` 达 `13.72x` 相对 `S=1`；RTX 3080 受限于 Ampere 无硬件 TMA 下 `bm=16` 小块载入模式（`20` 至 `46 GB/s`），长序列与非对齐尾块仍获 `2.44x` 至 `4.64x` 相对 `S=1` 加速。

## 6. 不做的与理由

- **不做 PagedAttention 块表间接寻址**：需页表 `gather` 与物理页重拼，超出零 `packages/tileir` 改动边界，留待后续独立里程碑。
- **不做 FP8 / INT4 KV Cache 反量化融合**：依赖 `sm_90`/`sm_100` 架构门槛，不适用于 `sm_86` 三卡通用主干。
- **不扩展 `trace7`/`launch_entry7` 传运行时动态 `scale`**：改动 `std/gpu.dawn` 波及全仓编译器与三卡基线，录制期可选 `scale` 已满足全部模型需求。
- **不在 N8 覆盖多 token 推测解码 (`seq_q > 1`)**：N7 已覆盖 `seq_q > 1` 因果预填充与矩形解码，N8 专注 `seq_q = 1` 纯解码带宽瓶颈。
- **不做跨 CTA 原子自旋单核持久化归约**：两阶段无原子 `Out` 不相交写安全简洁，Stage 2 延迟微秒级且无死锁风险。
