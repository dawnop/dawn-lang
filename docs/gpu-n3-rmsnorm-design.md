# GPU N3：RMSNorm 核与三卡数值及性能契约

> 状态：**current**。本文承接并推进 [GPU N3：residual + RMSNorm 数值 oracle 提案](gpu-residual-rmsnorm-oracle-design.md)，定义混合精度 RMSNorm 与融合 residual + RMSNorm 的工厂 API、单趟/两趟分块算法、独立宿主双层数值契约、12 项先红负控与三卡显存带宽对账口径。

## 1. 目标与边界

现有 `scripts/tile-golden/kernels.dawn` 仅含三个固定尺寸 F64 语料（`rms_norm`、`fused_rms_norm`、`llama_rms`），不含窄格式输入、动态 `eps` 参数、大隐层宽度分块或独立数值验收。N3 保持上述三个既有 F64 golden 一字节不动，同时交付一套面向 `BF16`、`F16`、`F32` 输入与 `F32`/`BF16`/`F16` 输出的 RMSNorm 工厂与三卡设备契约。

N3 工厂以统一泛型核心提供两个公开入口：

- `rmsnorm_record`：纯 RMSNorm（4 参数：`In x`、`In gamma(F32)`、`Scalar eps(F32)`、`Out y`）；
- `fused_rmsnorm_record`：融合 residual + RMSNorm（5 参数：`In x`、`In residual`、`In gamma(F32)`、`Scalar eps(F32)`、`Out y`）。

两者共享同一全链路 F32 平方归约、精确 `sqrt` + `div` 与权重缩放体，仅在入口多一个可选残差加项 `h = x.to(F32) + res.to(F32)`。本刀不修改 `packages/tileir`、`std/gpu.dawn`、`std/narrow.dawn` 与 `.github/workflows/*.yml`。

## 2. 公开 API 与精度合同

工厂驻留 `scripts/tile-golden/kernels.dawn`：

```dawn
pub type RmsNormShape = { rows: Int, dim: Int }
pub type RmsNormPlan = { block: Int, hints: ByArch[EntryHints] }

pub trait RmsNormElem[D] {
  fn rms_dtype() -> Dtype[D]
  fn rms_plan(dt: Dtype[D], arch: Arch, dim: Int) -> RmsNormPlan
}
```

提供 `BF16`、`F16`、`F32` 三个 `RmsNormElem` 实例。合法域在录制期静态检查并显式拒绝：`rows > 0`、`dim > 0`、`dim <= 16384`、`plan.block` 为 `[64, 2048]` 内的 2 的幂。默认块宽为未计时的保守初值 `min(1024, max(64, ceil_pow2(dim)))`。

对行 `r`、有效列 `0 <= j < dim`，逐步 F32 合同如下：

1. 载入 `x`（及可选 `residual`）的已量化位模式，立即精确提升至 F32；融合入口在 F32 内求和 `h = x32 + res32`；
2. 尾列经 `PadZero` 补 `+0.0`，使 `h^2 = +0.0` 不污染平方和；
3. 沿列在 F32 内做平方和归约 `sq = reduce_sum(h * h)`；
4. 除以真实列数 `dim`（而非 `block` 或 `ceil_pow2(dim)`），加上运行期传入的显式有限正 `Scalar(F32)` 参数 `eps`；
5. 采用 IEEE 754 正确舍入的 `sqrt(rounding<nearest_even>)` 与 `div(rounding<nearest_even>)`（无 FTZ），不静默替换为近似 `rsqrt`；
6. 在 F32 内乘以 `gamma[j]`（`F32`），仅在写出窄输出 `BF16`/`F16` 时执行一次 `ftof rounding<nearest_even>`。

## 3. 单趟与两趟分块算法

`cells` 要求 tile 维度为正 2 的幂，且 `Out` 不允许 `Free` 维度。为覆盖 LLM 常见非 2 的幂及大隐层宽度（`3072`、`4096`、`5120`、`6144`、`8192`、`12288`）同时保持零 `packages/tileir` 改动、静态不相交证明与自动 `grid = [rows, 1]`，采用单 CTA 负责一行的自适应分块：

- 设 `chunks = ceil_div(dim, block)`，`out_tile = max(block, ceil_pow2(dim))`；
- 输入 `x` 与 `res` 声明为 `In(dt, cells([rows, dim], [1, block], along = [Axis(0), Free], pad = PadZero))`，权重 `gamma` 声明为 `In(F32, cells([1, dim], [1, block], along = [Free, Free], pad = PadZero))`，输出声明为 `Out(out, cells([rows, dim], [1, out_tile]))`；
- **单趟路径（`chunks == 1`，`dim <= block`）**：读一次 `x`（及可选 `res`），在 F32 内完成平方归约、`rms = sqrt(sq / dim + eps)` 与 `(h / rms) * gamma`，单次 `store_cell(out, y.to(out_dt))` 写出；
- **两趟路径（`chunks > 1`，`dim > block`）**：第一趟用 `for k in d_range(0, chunks)` 逐块读入并累加 rank-0 F32 标量 `sq`（避免在寄存器中驻留整行 tile）；计算一次 `rms`；第二趟经宿主循环 `for j in range(0, chunks)` 展开调用 `store_sub(out, [0, j], y_chunk.to(out_dt))`。

录制回执由 `--rmsnorm-record <arch> <dir>` 输出 `plan <kernel> <rows> <dim> <block> <out_tile>` 与 `kernels <count>`，宿主消费端只读回执，不手抄块宽。

## 4. 独立宿主双层数值契约与 12 项先红负控

`scripts/tile-gpu-diff/rmsnorm_diff.dawn` 独立于工厂与 `tileref` 实现完整参考，所有参考值均从实际上传的量化位模式解码：

- **形状覆盖**：7 组核心形状 `(1, 1)`、`(3, 255)`、`(65, 256)`、`(17, 257)`、`(8, 3072)`、`(4, 4096)`、`(4, 5120)`，外加多块非整除尾块形状 `(3, 1539)` 与残差提升边界形状 `(4, 2)`；覆盖 `BF16 -> F32`、`F16 -> F32`、`F32 -> F32`、`BF16 -> BF16`、`F16 -> F16` 五档精度及纯/融合双入口。
- **Exact 解析层（`tolerance = 0.0`）**：
  - **E1 常幅与尾块**：`h = (-1)^(r+j)`、`eps = 3.0`、`gamma = 1.0`，精确输出 `(-1)^(r+j) / 2`；专捕除 `padded_D`、漏残差、漏 `eps`；
  - **E2 零行与残差消去**：交替全零行、`res = -x` 消去行与 A1 非零对照行，`eps = 3.0`，精确输出有限零与 `(-1)^j / 2`；
  - **E3 残差提升与归一化精度边界**：`dim = 2`，`x = [1, 1]`，`res = [d, -d]`（BF16 `2^-8`、F16 `2^-11`、F32 `2^-12`），`eps = 3 - d^2`，精确得 F32 `[1/2 + d/2, 1/2 - d/2]`；
  - **E4 窄累加与 FP16 平方溢出**：BF16 用 `dim = 257`、`h = 3.0`、`eps = 7.0`（平方和 `2313` 不可在 BF16 精确表示，精确输出 `0.75`）；F16 另配 `h = 256.0`、`eps = 196608.0`（`256^2 = 65536 > 65504` 在 F16 立即溢出 `+Inf`，F32 精确输出 `0.5`）；
  - **E5 窄输出 Midpoint 与权重保真**：`dim = 1`，在 `v = 0.5` 下测试 `gamma = 1 + 2^(-p-1)` 及其 `+/- 2^-23`（含变号版）跨越 `nearest_even` tie 点，并在 `v = 0.75` 下测试 `gamma = 1 + 2^(-p-1)` 捕获提前窄化 `gamma`；
  - **E6 非均匀 `gamma` 与末列**：`gamma[j] = (-1)^j * (1 + (j mod 4)/4)`，末列 `dim - 1` 置 `3.0`；
  - **精确 `sqrt + div` 区分度探针**：在 `dim = 256` 同行常值输入（32 组非 2 的幂 `h^2 + 2`）上与 F32 正确舍入精确值逐位比对，区分精确 `sqrt + div` 与近似 `rsqrt`。
- **General 容差层**：固定种子量化输入，由宿主 F64 参考算中心值 `r`，预登记误差包络 `E_rel = 4 * (g_N + 6 * u)`（`u = 2^-24`，`g_N = N * u / (1 - N * u)`，`E = E_rel * |r| + 1e-6`，零行 `0.0`）；窄输出档按传播区间端点经单调 `round_bf16`/`round_f16` 检验 `[lo_d, hi_d]`。
- **毒值与输出哨兵**：紧凑输入与 `gamma` 后附 `+Inf` 毒值（按回执 `out_tile` 与 `rows` 计算保守超界长度且不少于 `65536`）；输出后附 `SENT_ROWS = 64` 行 `-13.0` 哨兵并逐 lane 检查只读与哨兵不变性。
- **12 项先红负控**：`rmsnorm-div-padded-d`、`rmsnorm-drop-eps`、`rmsnorm-eps-outside-sqrt`、`rmsnorm-narrow-acc`、`rmsnorm-drop-gamma`、`rmsnorm-early-narrow`、`rmsnorm-drop-residual`、`rmsnorm-out-roundup`、`rmsnorm-pad-posinf`（三卡 100% 必红）、`rmsnorm-no-pad`（先验 `.tilebc` 移动，按设备实际结果判 `PASS` 或诚实 `SKIP`）、`rmsnorm-use-rsqrt` 与 `rmsnorm-type-rejections`（静态 `I32` 类型拒绝加录制期非法域拒绝）。

## 5. 显存带宽性能对账口径与三卡实测摘要

RMSNorm 属内存带宽受限算子，以有效带宽 `B_eff / t`（GB/s）与相对 PyTorch `torch.nn.functional.rms_norm` 的配对时间比评估：

- `B_eff = rows * dim * (sizeof(D) * (2 if fused else 1) + sizeof(O)) + dim * 4`（不把两趟重读计入有效字节，以真实反映两趟读入开销）；
- 计时形状为 `rows = 4096`，`dim` 取 `{1024, 3072, 4096, 5120, 8192, 12288}`，覆盖 `BF16 -> BF16` 与 `BF16 -> F32`（纯 RMSNorm 与融合 residual + RMSNorm），冷 L2（每样本前刷 2 倍 L2）、固定种子全尾数输入、15 轮交错配对计时；纯 `BF16 -> BF16` 对照 PyTorch 原生融合 `F.rms_norm`，其余对照 PyTorch 急切基线。实测结果用于报告与后续优化基准，不擅自更改本刀精确合同。

三张卡在全尺寸（含 `dim = 12288`、`block = 1024/2048`）下均实测 **`LOCAL_SIZE_BYTES = 0`**（零本地内存溢出）。代表性结果摘要（默认 `block = 1024`，精确 `sqrt + div`）：

| 架构 | 路径 | `d=1024` GB/s（比值） | `d=4096` GB/s（比值） | `d=8192` GB/s（比值） | `d=12288` GB/s（比值） |
|---|---|---:|---:|---:|---:|
| `sm_100` | pure `BF16->BF16` | 298.0（4.22x） | 636.4（4.48x） | 794.7（4.23x） | 874.0（3.95x） |
| `sm_100` | fused `BF16->BF16` | 403.0（1.17x） | 812.6（0.72x） | 968.7（0.60x） | 1049.7（0.56x） |
| `sm_100` | fused `BF16->F32` | 521.5（1.27x） | 1032.2（0.81x） | 1231.1（0.69x） | 1324.7（0.64x） |
| `sm_90` | pure `BF16->BF16` | 256.6（4.84x） | 508.3（4.28x） | 609.9（3.63x） | 653.3（3.34x） |
| `sm_90` | fused `BF16->BF16` | 348.5（1.06x） | 641.2（0.65x） | 747.1（0.57x） | 798.4（0.54x） |
| `sm_90` | fused `BF16->F32` | 437.7（1.25x） | 813.9（0.76x） | 947.1（0.67x） | 1007.6（0.64x） |
| `sm_86` | pure `BF16->BF16` | 655.5（0.96x） | 668.9（0.82x） | 590.6（0.89x） | 439.9（1.21x） |
| `sm_86` | fused `BF16->BF16` | 614.5（0.17x） | 687.6（0.17x） | 486.8（0.24x） | 367.8（0.26x） |
| `sm_86` | fused `BF16->F32` | 277.7（0.43x） | 593.2（0.29x） | 614.0（0.29x） | 550.0（0.28x） |

对照观察（仅作后续优化依据，不改本刀默认合同）：

- 融合入口在三张卡的 `dim >= 3072` 均稳定快于 PyTorch 急切实现（`sm_100` 约 1.2x 至 1.8x，`sm_90` 约 1.3x 至 1.9x，`sm_86` 约 3.6x 至 6.0x）；
- `sm_86` 上 `block = 1024` 在 `dim = 8192/12288` 优于 `block = 2048`（590.6 vs 460.0 GB/s）；`sm_90`/`sm_100` 上因每 CTA 占满 255 寄存器且 SMEM 较高，`block = 2048` 在 `dim = 12288` 可提升约 16.6%，`rsqrt` 在 `dim = 8192` 可较精确 `sqrt + div` 提升约 46% 至 52%。

## 6. 不做的事项与理由

- **不修改 `packages/tileir`、`std/gpu.dawn`、`std/narrow.dawn` 与 CI workflows**：现有 `reduce_sum`、`sqrt`、`div`、`to`、`Scalar(F32)`、`PadZero` 与 `store_sub` 已完整表达单趟与两趟 RMSNorm。
- **不做原地更新 `residual` 或双输出缓冲**：避免在首刀改变 `Out` 单写所有权契约，待后续真实 Transformer 消费者明确接口后再独立增刀。
- **不做 LayerNorm、GroupNorm、反向传播核或 Gemma `w + 1` 变体**：数学公式与梯度/偏置合同不同。
- **不做跨 CTA 归约（DSMEM / 原子累加）或 `dim > 16384`**：超出 Tile IR 13.4 单 CTA 合同，单 CTA 两趟分块已覆盖主流 LLM 隐层宽度。
- **不默认静默替换 `rsqrt` 或启用 FTZ**：近似指令会破坏 exact 解析证人合同。
- **不改动既有 `rms_norm`、`fused_rms_norm`、`llama_rms` F64 golden**：保持既有 golden 逐字节零漂移。
