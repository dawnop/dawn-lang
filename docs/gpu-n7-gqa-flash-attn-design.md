# GPU N7：生产级 GQA/MQA FlashAttention 核与三卡契约

> 状态：**current**。本文定义生产级分组查询注意力（GQA）与多查询注意力（MQA）FlashAttention 的工厂 API、六参零拷贝多 Batch 布局、右下角对齐因果偏移折叠、动态块稀疏早停、`-inf` 安全证明、独立宿主双层数值契约、12 项先红负控与三卡冷 L2 TFLOPS 对标口径。

## 1. 目标与边界

既有 `scripts/tile-golden/kernels.dawn` 中的 `fa_record` 仅覆盖方阵非因果多头注意力（MHA：`H_q == H_kv`、`M == N`、`BF16 -> F32` 与 `F64`），不含 GQA/MQA、因果掩码、因果块稀疏早停、矩形预填充/解码、`F16` 输入、`BF16/F16` 输出或动态 `kv_len` 前缀。K3-G（见 [tile-read-layout-design.md](tile-read-layout-design.md)）已交付 `Grouped(axis, group)` 与 `ReadView` 读布局原语，并将生产融合 GQA 留给后续里程碑。

N7 保持 `fa_record` 及全部既有 `flash_*`、`fatail_*` 与 N1/N2/N3/N4/N5/N6 golden 一字节不动，不修改 `packages/tileir`、`std/gpu.dawn`、`std/narrow.dawn` 或 `.github/workflows/*.yml`，新增两个公开录制入口：

- `gqa_flash_attn_record`：非因果 GQA/MQA FlashAttention（支持 `BF16`/`F16` 输入、`F32`/`BF16`/`F16` 输出、动态 `kv_len` 前缀与非对齐尾 query/尾 key）；
- `causal_gqa_flash_attn_record`：右下角对齐因果 GQA/MQA FlashAttention（同一六参 ABI，因果偏移折叠为 `offset = kv_len - seq_q`，支持方阵预填充、矩形分块预填充与单步解码，并在 `d_range` 上界实现因果块稀疏早停）。

## 2. 公开 API、布局与合法域契约

工厂驻留 `scripts/tile-golden/kernels.dawn`：

```dawn
pub type GqaFaShape = { batch: Int, hq: Int, hkv: Int, seq_q: Int, cap_kv: Int, d: Int }
pub type GqaFaPlan = { bq: Int, bk: Int, hints: ByArch[EntryHints] }

pub trait GqaFaElem[D] {
  fn gqa_fa_dtype() -> Dtype[D]
  fn gqa_fa_plan(dt: Dtype[D], arch: Arch, d: Int) -> GqaFaPlan
}
```

提供 `BF16` 与 `F16` 两个 `GqaFaElem` 实例（Tensor Core MMA 累加至 `F32`）。两入口均复用六参 `trace6` / `launch_entry6`：`(In q, In k, In v, Out o, Scalar(F32) scale, Scalar(I32) kv_len)`。

- **扁平 3D 零拷贝多 Batch 布局**：`Q` 与 `O` 为 `[batch * hq, seq_q, d]`（行主序，与 4D `[batch, hq, seq_q, d]` 内存同构），`K` 与 `V` 为 `[batch * hkv, cap_kv, d]`。设 `group = hq / hkv`：
  - `qo = cells([batch * hq, seq_q, d], [1, bq, d], along = [Axis(2), Axis(0), Axis(1)], squeeze = [0])`
  - `kv = cells([batch * hkv, cap_kv, d], [1, bk, d], along = [Grouped(2, group), Free, Axis(1)], squeeze = [0])`
  对任意 `0 <= b < batch` 与 `0 <= qh < hq`，平铺查询头 `idx_q = b * hq + qh` 经整数整除得 `floor(idx_q / group) == b * hkv + floor(qh / group)`，涵盖 `g = 1`（MHA）、`g = 3`（非 2 的幂）、`g = 4/8`（GQA）与 `g = hq`（MQA），无跨 batch 错读。
- **录制期合法域检查**：静态拒绝非 `BF16/F16` 输入（如 `F32`/`I32`），录制期拒绝非正维、`hq % hkv != 0`、`d != 64 && d != 128`、`bq/bk` 非 `[16, 256]` 内 2 的幂以及 `I32` 元素偏移溢出。
- **默认三卡 Plan 表**：沿用三卡无溢出块宽：`Sm100` (`d=64 -> 256x64`, `d=128 -> 256x128`)、`Sm90` (`d=64 -> 64x128`, `d=128 -> 64x64`)、`Sm86`/`Generic` (`64x64`)。

## 3. 自然尺度、因果偏移折叠、块稀疏早停与 `-inf` 安全证明

1. **自然尺度语义**：宿主传入自然缩放系数 `scale = 1 / sqrt(d)`；核体在循环外一次性计算标量 `log2_scale = scalar(scale) * f_const(F32, f32(1.4426950408889634))`，内循环沿用 `exp2(scores - m_new, ftz = true)` 与 `div(acc, l, approx = true, ftz = true)`。
2. **动态前缀与单一有效列上界**：通过 `keys = read_prefix(k, 1, idx_of(scalar(kv_len)))`、`values = read_prefix(v, 1, idx_of(scalar(kv_len)))` 收窄有效 KV 长度。循环外计算有效列上界：
   - 非因果：`eff_limit = sub_i(scalar(kv_len), i_const(1))`；
   - 因果：`q_row = coord(block_id(0) * idx_const(bq), [bq, 1], 0, 1)`，
     `eff_limit = min_i(add_i(q_row, sub_i(scalar(kv_len), i_const(seq_q))), sub_i(scalar(kv_len), i_const(1)))`。
   内循环仅做一次 `le_i(k_col, eff_limit)` 与 `select(valid, scores, -INFINITY)`，同步完成未来区掩码、尾 key 掩码及尾 query 行安全截断。
3. **因果块稀疏早停**：非因果循环 `read_blocks(keys, 1)` 块；因果循环 `min_i(read_blocks(keys, 1), ceil_div((q_blk + 1) * bq + (kv_len - seq_q), bk))` 块，在方阵长序列下跳过约 50% 未来 KV 块。
4. **`(-inf) - (-inf) = NaN` 安全证明**：有限域前置条件为非因果 `1 <= kv_len <= cap_kv`、因果 `1 <= seq_q <= kv_len <= cap_kv`。在此合同下，任意行（含尾 query 行）均满足 `eff_limit >= 0`，首块 `j = 0` 的第 0 列必有效且得分有限，故 `j = 0` 后 `m_new` 必有限，`alpha = exp2(-INFINITY, ftz = true) = 0.0` 无 `NaN`；对 `j >= 1` 即使该块全被掩码，仍保持 `m_new = m`、`alpha = 1.0`、`p = 0.0`，无任何 `NaN`。

CLI 回执由 `--gqa-fa-record <arch> <dir>` 输出 `plan <kernel> <batch> <hq> <hkv> <seq_q> <cap_kv> <d> <bq> <bk> <causal> <in_dt> <out_dt>` 与 `kernels <count>`。

## 4. 独立宿主双层数值契约与 12 项先红负控

`scripts/tile-gpu-diff/gqa_fa_diff.dawn` 独立于工厂与 `tileref` 在 F64 内从实际上传量化位模式计算参考；输入尾部及动态前缀后缀 `[kv_len, cap_kv)` 填 `+INFINITY` 毒值，输出尾部附 `SENT_ROWS = 64` 行 `-1280.0` 哨兵：

- **Exact 精确层（`max-error = 0.0`）**：
  - **E1 多 Batch + 异 KV 头符号二进均值**：`Q = K = 0`、`kv_len = 2^p`、`V` 按 `(batch, kv_head)` 赋予相反符号与列步进、首尾 key 施加零和对称扰动，覆盖 `g = 1, 3, 4, 8`；
  - **E2 动态前缀 + 尾 Key `+Inf` 毒区**：`cap_kv > kv_len`，后缀区全置 `+INFINITY`；
  - **E3 缩放分离 One-Hot**：唯一活跃 key 得分 `+16.0`、其余 `-16.0`，精确输出该行 `V`；
  - **E4 因果未来区 `+64.0` 毒饵**：允许区放 `2^p` 个 `0.0` 得分 key，未来区全置 `+64.0`，覆盖方阵、矩形预填充与单步解码；
  - **E5 多块跨界抬峰重缩放**：块 0 得分 `0.0`、块 1 得分 `+4.0`，专捕漏乘 `alpha` 与仅漏乘 `acc * alpha`。
- **General 一般容差层**：固定种子全尾数随机 `Q/K/V`，F64 独立参考，F32 输出受预登记分析包络约束，BF16/F16 输出受单调舍入区间约束；接入 `run.sh` 追加台账摘要 `gqafa:exact=.. tolerance=..`。
- **12 项先红负控（`scripts/tile-golden/mutate.py`）**：`gqa-fa-drop-scale`、`gqa-fa-drop-log2e`、`gqa-fa-drop-prefix-mask`、`gqa-fa-drop-causal-mask`、`gqa-fa-causal-strict-lt`、`gqa-fa-causal-drop-offset`、`gqa-fa-causal-early-stop-short`、`gqa-fa-drop-online-alpha`、`gqa-fa-drop-v-rescale`、`gqa-fa-ignore-kv-len`、`gqa-fa-out-roundup` 与 `gqa-fa-type-rejections`。

## 5. 三卡台账与冷 L2 TFLOPS 性能对账

对标 PyTorch（`2.11.0+cu130`）`F.scaled_dot_product_attention(..., enable_gqa=True)`，覆盖 Llama-3-8B `(B=4, H_q=32, H_kv=8, D=128)`、Qwen-2.5-7B `(B=4, H_q=28, H_kv=4, D=128)` 与 Llama-3-70B `(B=2, H_q=64, H_kv=8, D=128)` 的非因果/因果预填充 TFLOPS，以及 Llama-3-8B `seq_q = 1, kv_len in {1024, 4096, 8192}` 单阶段 Decode 带宽基线（冷 L2 每轮清刷 `2 * L2`，交替测 15 轮，固定种子 `20261218`），并核验每实例寄存器与 `CU_FUNC_ATTRIBUTE_LOCAL_SIZE_BYTES`。

### 5.1 三卡设备台账汇总

三卡均在 `commit = 4f9e90a9e2b0`、`inputs = 55f6bc5c4c7e`、`tileiras 13.5.37` 下跑满完整 `./scripts/tile-gpu-diff/run.sh --record`，GQA FlashAttention 家族全部 21 核均记录 `gqafa:exact=49 tolerance=43`，既有全部核家族零漂移，11 项设备负控在三卡均 100% 硬性变红（0 SKIP）：

| 架构 | 设备与驱动 | 日期 | `inputs` | GQA FA 摘要 | 设备负控 | 基准 `LOCAL_SIZE_BYTES` 与寄存器 |
| --- | --- | --- | --- | --- | --- | --- |
| `sm_100` | NVIDIA B200（`580.159.04`） | 2026-12-18 | `55f6bc5c4c7e` | `exact=49 tolerance=43` | 11/11 硬红 | `8` B（`256x128` 帧），`168` regs |
| `sm_90` | NVIDIA H200（`580.95.05`） | 2026-12-18 | `55f6bc5c4c7e` | `exact=49 tolerance=43` | 11/11 硬红 | 23/23 全部为 `0`，`128` regs |
| `sm_86` | NVIDIA GeForce RTX 3080（`617.42`） | 2026-12-18 | `55f6bc5c4c7e` | `exact=49 tolerance=43` | 11/11 硬红 | 23/23 全部为 `0`，`239` 至 `245` regs |

### 5.2 三卡冷 L2 Prefill TFLOPS 与 Decode 带宽对账（Dawn vs PyTorch SDPA）

下表记录全部 23 组 `BF16 -> BF16` 场景的中位 TFLOPS（Prefill）或有效带宽 GB/s（Decode）及配对时间比（`Dawn / PyTorch`）。全部 69 组实测相对 PyTorch SDPA 的最大绝对误差均在 BF16 精度内（`<= 3.91e-3`）：

| 模型与模式 | `seq_q / kv_len` | B200（TFLOPS 或 GB/s, 比值） | H200（TFLOPS 或 GB/s, 比值） | RTX 3080（TFLOPS 或 GB/s, 比值） |
| --- | --- | --- | --- | --- |
| Llama-3-8B 非因果 | `512` | `305.2 TF` (`2.12x`) | `335.1 TF` (`1.28x`) | `37.2 TF` (`1.29x`) |
| Llama-3-8B 因果 | `512` | `171.2 TF` (`1.81x`) | `223.7 TF` (`1.02x`) | `27.7 TF` (`1.27x`) |
| Llama-3-8B 非因果 | `1024` | `536.9 TF` (`1.98x`) | `436.0 TF` (`1.31x`) | `37.7 TF` (`1.45x`) |
| Llama-3-8B 因果 | `1024` | `326.3 TF` (`2.02x`) | `338.5 TF` (`1.12x`) | `33.5 TF` (`1.28x`) |
| Llama-3-8B 非因果 | `2048` | `727.2 TF` (`2.02x`) | `497.1 TF` (`1.31x`) | `41.8 TF` (`1.28x`) |
| Llama-3-8B 因果 | `2048` | `522.2 TF` (`1.99x`) | `430.5 TF` (`1.19x`) | `37.1 TF` (`1.49x`) |
| Llama-3-8B 非因果 | `4096` | `857.6 TF` (`1.78x`) | `510.7 TF` (`1.34x`) | `42.8 TF` (`1.37x`) |
| Llama-3-8B 因果 | `4096` | `692.7 TF` (`1.90x`) | `467.4 TF` (`1.26x`) | `42.1 TF` (`1.34x`) |
| Qwen-2.5-7B 非因果 | `512` | `287.8 TF` (`2.04x`) | `288.4 TF` (`1.26x`) | `39.5 TF` (`1.45x`) |
| Qwen-2.5-7B 因果 | `512` | `163.4 TF` (`1.79x`) | `206.6 TF` (`1.01x`) | `35.5 TF` (`1.37x`) |
| Qwen-2.5-7B 非因果 | `1024` | `501.9 TF` (`1.92x`) | `427.5 TF` (`1.32x`) | `37.4 TF` (`1.74x`) |
| Qwen-2.5-7B 因果 | `1024` | `322.6 TF` (`1.94x`) | `332.6 TF` (`1.12x`) | `41.9 TF` (`1.36x`) |
| Qwen-2.5-7B 非因果 | `2048` | `701.2 TF` (`1.91x`) | `489.9 TF` (`1.32x`) | `42.0 TF` (`1.31x`) |
| Qwen-2.5-7B 因果 | `2048` | `517.3 TF` (`1.97x`) | `419.8 TF` (`1.19x`) | `37.3 TF` (`1.69x`) |
| Qwen-2.5-7B 非因果 | `4096` | `848.6 TF` (`1.74x`) | `520.3 TF` (`1.32x`) | `43.5 TF` (`1.34x`) |
| Qwen-2.5-7B 因果 | `4096` | `696.1 TF` (`1.91x`) | `471.6 TF` (`1.26x`) | `42.0 TF` (`1.35x`) |
| Llama-3-70B 非因果 | `1024` | `536.9 TF` (`1.98x`) | `431.4 TF` (`1.32x`) | `45.8 TF` (`1.33x`) |
| Llama-3-70B 因果 | `1024` | `326.1 TF` (`2.02x`) | `338.5 TF` (`1.11x`) | `42.1 TF` (`1.42x`) |
| Llama-3-70B 非因果 | `4096` | `857.7 TF` (`1.78x`) | `488.9 TF` (`1.34x`) | `43.8 TF` (`1.36x`) |
| Llama-3-70B 因果 | `4096` | `701.6 TF` (`1.89x`) | `468.6 TF` (`1.26x`) | `42.2 TF` (`1.35x`) |
| Llama-3-8B Decode | `1 / 1024` | `421.7 GB/s` (`3.00x`) | `868.5 GB/s` (`1.07x`) | `148.2 GB/s` (`2.85x`) |
| Llama-3-8B Decode | `1 / 4096` | `662.6 GB/s` (`3.96x`) | `1257.8 GB/s` (`1.61x`) | `155.4 GB/s` (`4.35x`) |
| Llama-3-8B Decode | `1 / 8192` | `749.2 GB/s` (`4.73x`) | `1357.6 GB/s` (`1.94x`) | `156.3 GB/s` (`4.82x`) |

实测结果印证三点设计判断：第一，动态 `loop_blocks` 因果块稀疏早停生效显著（`s=4096` 下三卡因果耗时较非因果下降 `1.62x` 至 `1.97x`）；第二，H200 上 `s=512` 因果预填充与 PyTorch SDPA 基本持平（`1.01x` 至 `1.02x`），长序列 `s=4096` 达 `520.3 TFLOPS`（B200 达 `857.7 TFLOPS`、RTX 3080 达 `45.8 TFLOPS`）；第三，单阶段 Decode 在长 KV（`kv_len=8192`）下受限于每头单 CTA 并行度（比值 `1.94x` 至 `4.82x`），为后续 N8 两阶段 Split-KV Decode 提供了明确的量化基线。

## 6. 不做的与理由

- **不在 N7 实现 Split-KV / FlashDecoding**：两阶段 `part + reduce` ABI 与分片策略独立归属 N8，先以 N7 固化单阶段 GQA/MQA 合同。
- **不在 N7 实现 PagedAttention 或 Ragged 批处理**：需页表 gather 与变长视图扩展，超出零 `packages/tileir` 改动边界。
- **不在 N7 实现 FlashAttention 反向传播**：反向 `dQ/dK/dV` 属独立训练里程碑。
- **不在 N7 修改既有五参 `fa_record` 或其 12 组 `flash_*` golden**：保持既有 MHA 与站点 `gpu-map` 零回归。
- **不在 N7 引入 ALiBi / Sliding Window / Logit Softcapping**：作为后续得分修饰选配，不混入首刀验收面。
