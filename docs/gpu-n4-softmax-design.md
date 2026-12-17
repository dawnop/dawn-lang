# GPU N4：混合精度行 Softmax 与因果掩码 Softmax 核与三卡契约

> 状态：**current**。本文定义混合精度行 Softmax 与因果掩码行 Softmax 的工厂 API、单趟与两趟在线分块算法、`-inf` 安全证明、独立宿主双层数值契约、12 项先红负控与三卡冷 L2 显存带宽对账口径。

## 1. 目标与边界

现有 `scripts/tile-golden/kernels.dawn` 仅含三个固定尺寸 F64 语料（`softmax`、`attn_softmax`、`idx_softmax`），不含混合精度输入、大列宽在线分块、动态因果偏移参数或独立设备数值验收。N4 保持上述三个既有 F64 golden 与全部 N1/N2/N3 golden 一字节不动，同时交付一套面向 `BF16`、`F16`、`F32` 输入与 `F32`/`BF16`/`F16` 输出的 2D `[rows, cols]` Softmax 工厂与三卡设备契约。

N4 工厂提供两个公开录制入口：

- `softmax_record`：标准行 Softmax（2 参数：`In x[rows, cols]`、`Out y[rows, cols]`）；
- `causal_softmax_record`：因果掩码行 Softmax（3 参数：`In x[rows, cols]`、`Scalar(I32) causal_offset`、`Out y[rows, cols]`，允许列集合为 `j <= row_i + causal_offset` 且 `j < cols`）。

两者共享同一全链路 F32 最大值归约、平移指数、在线重缩放与精确除法核心，仅在加载块处按是否因果选择 `select(le_i(col_j, limit), raw, -inf)`。本刀不修改 `packages/tileir`、`std/gpu.dawn`、`std/narrow.dawn`、FlashAttention 核或 `.github/workflows/*.yml`。

## 2. 公开 API 与精度合同

工厂驻留 `scripts/tile-golden/kernels.dawn`：

```dawn
pub type SoftmaxShape = { rows: Int, cols: Int }
pub type SoftmaxPlan = { block: Int, hints: ByArch[EntryHints] }

pub trait SoftmaxElem[D] {
  fn softmax_dtype() -> Dtype[D]
  fn softmax_plan(dt: Dtype[D], arch: Arch, cols: Int) -> SoftmaxPlan
}
```

提供 `BF16`、`F16`、`F32` 三个 `SoftmaxElem` 实例。合法域在录制期静态检查并显式拒绝：`rows > 0`、`cols > 0`、`cols <= 16384`、`plan.block` 为 `[64, 2048]` 内的 2 的幂。默认块宽为未计时的保守初值 `min(1024, max(64, ceil_pow2(cols)))`。

对行 `r`、有效列 `0 <= j < cols`，逐步 F32 合同如下：

1. 载入 `x` 的已量化位模式并提升至 F32（同型 `F32` 不发射 `ftof`），尾列 `[cols, chunks * block)` 经 `PadNegInf` 硬件视图读为 `-INFINITY`；
2. 若为因果入口，构造列坐标 `col_j = coord(k * idx_const(block), [1, block], 1, 1)` 与行限 `limit = add_i(idx_as_tile(block_id(0)), scalar(offset))`，对 `col_j > limit` 置 `-INFINITY`；
3. 全链路在 F32 内完成行最大值 `reduce_max`、平移 `t - m`、指数 `exp`（`rounding<full>`，非 `exp2_ftz`）、行和 `reduce_sum`（及在线重缩放 `l * alpha`）与除法 `div`（IEEE `rounding<nearest_even>`，非 `approx`）；
4. 仅在写出窄输出 `BF16`/`F16` 时执行单次 `ftof rounding<nearest_even>`。

有限域边界声明：验收域为有限输入且 `causal_offset >= 0`（保证每行第 0 列必在因果窗口内，不存在全 `-inf` 行）。全 `-inf` 行（含 `offset < 0` 使首行全掩码）与 `NaN`/`+Inf` 输入不冒充有限域通过。

## 3. 单趟与两趟在线分块算法及 `-inf` 安全证明

为在零 `packages/tileir` 改动前提下覆盖非 2 的幂及大列宽（`255`、`257`、`1539`、`3072`、`4096`、`5120`、`8192`、`16384`），采用单 CTA 负责一行的自适应分块：

- 设 `chunks = ceil_div(cols, block)`，`out_tile = max(block, ceil_pow2(cols))`；
- 输入 `x` 声明为 `In(dt, cells([rows, cols], [1, block], along = [Axis(0), Free], pad = PadNegInf))`，输出 `y` 声明为 `Out(out, cells([rows, cols], [1, out_tile]))`，自动导出 `grid = [rows, 1, 1]`，真实 `extent = [rows, cols]` 屏蔽越界写；
- **单趟快速路径（`chunks == 1`，`cols <= block`，理想流量 `1R + 1W`）**：读一次 `t`，算 rank-0 `m = reduce_max(reshape(t, [block]), dim = 0)`、`ex = exp(t - m)`、`l = reduce_sum(reshape(ex, [block]), dim = 0)`，单次 `store_cell(y, (ex / l).to(out_dt))` 写出；
- **两趟在线分块路径（`chunks > 1`，`cols > block`，流量 `2R + 1W`）**：第一趟用 `for k in d_range(0, chunks)` 仅携带两个 rank-0 F32 标量 `(m, l)`（初值 `(-INFINITY, 0.0)`），每块更新 `m_new = max(m, m_blk)`、`alpha = exp(m - m_new)`、`p_blk = exp(t - m_new)`、`l = l * alpha + sum_blk`、`m = m_new`；第二趟用宿主展开 `for j in range(0, chunks)` 调用 `store_sub(y, [0, j], (exp(t - m) / l).to(out_dt))`。

`(-inf) - (-inf) = NaN` 安全性证明：在有限输入与 `causal_offset >= 0` 合同下，每行第 0 列 `j = 0 <= row_i + causal_offset` 必位于 `k = 0` 块内且为有限值。因此 `k = 0` 时 `m_blk` 有限、`m_new = m_blk` 有限、`m - m_new = -INFINITY`、`alpha = exp(-INFINITY) = +0.0`、`l * alpha = 0.0`，绝不产生 `NaN`。对 `k >= 1`，`m` 已有限：若因果未来块全为 `-INFINITY`，则 `m_new = m`、`m - m_new = 0.0`、`alpha = 1.0`、`p_blk = 0.0`，`l` 逐位保持不变；若 `m_blk > m`，则 `m - m_new < 0` 有限，`alpha in [0, 1)` 精确执行在线重缩放。

录制回执由 `--softmax-record <arch> <dir>` 输出 `plan <kernel> <rows> <cols> <block> <out_tile> <causal>` 与 `kernels <count>`，宿主消费端仅读回执，不手抄块宽。

## 4. 独立宿主双层数值契约与 12 项先红负控

`scripts/tile-gpu-diff/softmax_diff.dawn` 独立于工厂与 `tileref` 实现完整参考，所有参考值均从实际上传的量化位模式解码：

- **形状覆盖**：8 组验收形状 `(1, 1)`、`(4, 255)`、`(65, 256)`、`(17, 257)`、`(8, 3072)`、`(4, 4096)`、`(4, 5120)` 以及两趟非整除尾块形状 `(3, 1539)`；覆盖 `BF16 -> F32`、`F16 -> F32`、`F32 -> F32`、`BF16 -> BF16`、`F16 -> F16` 五档精度及非因果/因果双入口（因果含方阵 `offset = 0` 与矩形预填充 `offset = cols - rows`）。
- **Exact 解析层（`tolerance = 0.0`）**：
  - **E1 等值大偏移与 2 的幂均匀分布**：`cols in {1, 256, 4096}`（及因果 `2^p` 行）填入 `+100.0`（`exp(100)` 溢 F32），精确输出有效列 `2^-p`、掩码列 `0.0`，专捕漏减最大值与因果边界错位；
  - **E2 零值活跃集与非 2 的幂尾列污染**：覆盖 `cols in {255, 257, 1539, 3072, 5120}`，选 16 个有效列（含首末列）置 `0.0`、其余有效列置 `-1000.0`，精确输出活跃列 `0.0625`、其余 `0.0`，专捕 `PadZero` 与尾列污染；
  - **E3 全负行 One-Hot 与跨块最大值抬升**：交替行最大值 `-200.0` 与 `+200.0`，热点遍历首列、块尾、次块首列与末列，精确输出 one-hot `1.0`；
  - **E4 多块等高累加覆盖（`cols > block`）**：块 0/1/2 分别放 2/2/4 个 `0.0`（其余 `-1000.0`），精确总和 `8.0`、输出 `0.125`，专捕漏块或丢弃旧和；
  - **E5 因果未来极大值毒饵**：允许区放 `2^p` 个 `0.0`，未来区全置 `+500.0`，测 `offset = 0` 与 `offset = cols - rows`，专捕漏掩码、`lt_i` 与丢弃 `offset`；
  - **E6 窄格式 2 的幂均匀证人**：`cols = 256` 全置 `0.0`，精确得 `2^-8`。
- **在线重缩放与窄累加一般层证人**：
  - **G_online**：`cols > block` 跨块递增 `0.0 / +1.0 / +2.0`，逼出两次非平凡 `alpha = exp(-1)`，专捕漏乘或置零 `alpha`；
  - **G_acc**：BF16 `cols = 257` 全 `0.0`（BF16 在 `256` 处步长 `2.0`）、F16 `cols = 4096` 含 `2049` 个 `0.0`（F16 在 `2048` 处步长 `2.0`）与 F32 `[1.0, 1.0 - 2^-12]`，专捕窄格式 `exp`/求和与输入窄化。
- **General 一般容差层（固定 F64 参考 + 预登记分析包络）**：固定种子非均匀输入落在 `[-8.0, 8.0]`（`span <= 16.0`），`u = 2^-24`、`gamma_N = N * u / (1 - N * u)`、`delta_e = (span + 3) * u`、`delta_l = delta_e + gamma_N + (chunks - 1) * (span + 4) * u`、`E_rel = 4 * (delta_e + delta_l + u)`。F32 输出要求 `|got - r| <= E_rel * r + 1e-6` 且掩码位严格 `0.0`；窄输出 `BF16/F16` 校验单调舍入区间 `[lo_d, hi_d]`；同时校验行概率和守恒 `|sum_j got - 1.0| <= N * (E_rel + u_out)`。输入尾部填 `+Inf` 毒值，输出尾部附 `SENT_ROWS = 64` 行 `-13.0` 哨兵并校验输入只读不变。
- **12 项先红负控（`scripts/tile-golden/mutate.py`）**：`softmax-no-max-subtract`、`softmax-pad-zero`、`softmax-pad-posinf`、`softmax-no-pad`（验 `.tilebc` 字节变化后按架构分流）、`softmax-online-drop-alpha`、`softmax-online-zero-alpha`、`softmax-causal-drop-mask`、`softmax-causal-strict-lt`、`softmax-causal-drop-offset`、`softmax-narrow-acc`、`softmax-out-roundup` 与 `softmax-type-rejections`。

## 5. 三卡台账与冷 L2 有效显存带宽对账

有效显存带宽统一按最小理想 `1R + 1W` 字节计：`B_eff = rows * cols * (sizeof(D) + sizeof(O))`，从而真实量化 `cols > block` 两趟重读的带宽惩罚。基准固定 `rows = 4096`、`cols in {256, 1024, 3072, 4096, 8192, 16384}`，覆盖非因果与 `offset = 0` 因果、`BF16 -> BF16` 与 `BF16 -> F32`，与 `torch.nn.functional.softmax(x.float(), dim=-1).to(out_dtype)` 在冷 L2 下做 7 轮配对测量，同时核验每实例 `LOCAL_SIZE_BYTES == 0`。

三卡实测带宽与配对时间比将在三卡全量录账与基准完成后回填本节。

## 6. 不做的与理由

- **不修改 `packages/tileir`、`std/gpu.dawn`、`std/narrow.dawn` 与 FlashAttention**：全部原语已就绪，N4 严格限定为独立 2D `[rows, cols]` 核，不触碰 K3 融合注意力保留边界。
- **不将 `exp` 默认合同静默替换为 `exp2(ftz = true)`**：精确 `exp(rounding<full>)` 是默认数值合同；`exp2(ftz)` 仅作为基准对比数据汇报，不改动默认实现。
- **不做跨 CTA DSMEM 或原子归约**：超出单 CTA 合同边界；单 CTA 两趟在线分块覆盖 `cols <= 16384` 已满足主流上下文与中等词表需求。
- **不在 `softmax_record` 中自动支持全 `-inf` 行的任意输出约定**：全 `-inf` 行在标准数学定义下无有限概率分布，验收域明确限定为有限输入与 `causal_offset >= 0`。
