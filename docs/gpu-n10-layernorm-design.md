# GPU N10：LayerNorm 与 Fused Residual+LayerNorm 核与三卡契约

> 状态：**current**。本文承接 [GPU N3：RMSNorm 核与三卡数值及性能契约](gpu-n3-rmsnorm-design.md) 与 [GPU N9：融合在线交叉熵损失（Fused Online Cross-Entropy Loss）核与三卡契约](gpu-n9-cross-entropy-design.md)，定义面向 Transformer/ViT/BERT/GPT-2/DiT 骨干的混合精度 LayerNorm（含偏置与无偏置）及融合 Residual+LayerNorm 工厂、单块 1 趟居中尾列掩码与多块 2 趟分块并行 Chan-Welford 方差算法、独立 FP64 宿主数值契约、12 项先红负控与三卡冷 L2 有效带宽对账口径。

## 1. 目标与零后端改动边界

既有 `scripts/tile-golden/kernels.dawn` 中的 F64 语料核 `layer_norm` 与 N3 `rmsnorm_*` golden 保持逐字节不动。N10 在**零修改 `packages/tileir/`、`std/gpu.dawn`、`std/narrow.dawn`、`runtime/c/` 与 `.github/workflows/*.yml`** 的前提下，交付三个共享单核核心的公开录制入口：

- `layernorm_record`（5 参数 `trace5`）：`In x(D)`、`In gamma(F32)`、`In beta(F32)`、`Scalar eps(F32)`、`Out y(O)`，计算 `y = (x - E[x]) / sqrt(Var[x] + eps) * gamma + beta`；
- `layernorm_nobias_record`（4 参数 `trace4`）：`In x(D)`、`In gamma(F32)`、`Scalar eps(F32)`、`Out y(O)`，计算无偏置版本 `y = (x - E[x]) / sqrt(Var[x] + eps) * gamma`；
- `residual_layernorm_record`（6 参数 `trace6`）：`In x(D)`、`In residual(D)`、`In gamma(F32)`、`In beta(F32)`、`Scalar eps(F32)`、`Out y(O)`，在 F32 内先计算 `h = x.to(F32) + residual.to(F32)` 再执行相同归一化，消除中间 `[rows, dim]` 张量往返读写。

`LayerNormElem[D]` 在库层保留 `BF16`、`F16`、`F32` 输入与 `F32`/`BF16`/`F16` 输出泛型抽象；对外面向读者的前端、站点与文档示例遵循 `BF16` 呈现约定，不向用户界面暴露多精度分支。

## 2. 公开 API 与录制期合法域

工厂驻留 `scripts/tile-golden/families/layernorm/kernels.dawn`（经 L0-b 按家族独立源码机制登记于 `scripts/tile-gpu-diff/families.json`，保持 `scripts/tile-golden/kernels.dawn` 零改动）：

```dawn
pub type LayerNormShape = { rows: Int, dim: Int }
pub type LayerNormPlan = { block: Int, hints: ByArch[EntryHints] }

pub trait LayerNormElem[D] {
  fn ln_dtype() -> Dtype[D]
  fn ln_plan(dt: Dtype[D], arch: Arch, dim: Int) -> LayerNormPlan
}
```

合法域在录制期静态检查并显式拒绝：`rows > 0`、`dim > 0`、`dim <= 16384`、`plan.block` 为 `[64, 2048]` 内的 2 的幂；非 `BF16`/`F16`/`F32` 输入（如 `I32`/`F64`）由类型检查器经 `LayerNormElem` 静态拒绝。默认块宽沿用 N3 实测零溢出基线 `block = min(1024, max(64, ceil_pow2(dim)))`，`hints = []`。

## 3. 单块 1 趟居中与多块 2 趟分块并行 Chan-Welford 算法

LayerNorm 若采用单趟 `E[x^2] - E[x]^2`，在典型大均值平移输入 `x_j = 10000.0 + (-1)^j`（真值 `mean = 10000.0`, `var = 1.0`）下因 `ulp(10^8) = 8.0`，`(10000 +/- 1)^2` 在 FP32 舍入后相减直接坍缩为 `var = 0.0`（或出现负方差致 `sqrt(var + eps) = NaN`）；而朴素三趟居中又会多产生 50% HBM 读流量。N10 采纳**单块 1 趟居中 + 多块 2 趟分块并行 Chan-Welford**（Chan, Golub & LeVeque 1979）：

1. **几何布局**：设 `chunks = ceil_div(dim, block)`，`out_tile = max(block, ceil_pow2(dim))`。输入 `x` 与 `residual` 声明为 `In(dt, cells([rows, dim], [1, block], along = [Axis(0), Free], pad = PadZero))`，权重 `gamma`/`beta` 声明为 `In(F32, cells([1, dim], [1, block], along = [Free, Free], pad = PadZero))`，输出声明为 `Out(out, cells([rows, dim], [1, out_tile]))`，自动绑定 `grid = [rows, 1]`（每 CTA 一行）。
2. **单块路径（`chunks == 1`，`dim <= block`）**：单次读入 `h` 常驻寄存器：
   - 计算行均值 `mean = reduce_sum(h) / dim`（`PadZero` 尾列贡献 `+0.0` 不改变分子）；
   - 以显式尾列掩码 `valid = lt_i(coord(0, [1, block], 1, 1), i_const(dim))` 计算居中差 `diff = select(valid, h - mean, 0.0)`，屏蔽 `PadZero` 尾列产生的 `-mean` 幽灵平方贡献；
   - 计算总体方差 `var = reduce_sum(diff * diff) / dim`，以 IEEE 754 正确舍入的 `sqrt(var + eps)` 与 `div` 归一化后乘 `gamma`（可选加 `beta`），经单次 `store_cell(out, y.to(out_dt))` 写出。全程 1 趟 HBM 读、0 灾难抵消。
3. **多块路径（`chunks > 1`，`dim > block`）**：
   - **Pass 1（分块并行 Chan-Welford 归约）**：维护 3 个 rank-0 F32 状态 `(n_acc, mean_acc, m2_acc)`（初始均为 `0.0`），在 `for k in d_range(0, chunks)` 中对第 `k` 块求有效列数 `n_k = int_to_float(min_i(block, dim - k * block), F32)`、块内均值 `mean_k = reduce_sum(h) / n_k`、带尾列掩码 `lt_i(cols, dim)` 的块内居中二阶矩 `m2_k = reduce_sum(diff_k * diff_k)`，再按无损并行合并公式更新：
     `n_new = n_acc + n_k`，`delta = mean_k - mean_acc`，`mean_acc = mean_acc + delta * (n_k / n_new)`，`m2_acc = m2_acc + m2_k + delta * delta * (n_acc * n_k / n_new)`，`n_acc = n_new`。块内先减 `mean_k` 立即消除大均值平移项，且 `m2_k >= 0` 与合并项非负共同保证数学非负方差 `var = m2_acc / dim >= 0`。
   - **Pass 2（归一化写回）**：计算一次精确 `std = sqrt(var + eps)`，经宿主展开 `for j in range(0, chunks)` 读回对应分片完成 `((h - mean_acc) / std) * gamma (+ beta)` 并调用 `store_sub(out, [0, j], y.to(out_dt))`。HBM 读趟数与 N3 RMSNorm 持平（2 趟），三架构均守住 `LOCAL_SIZE_BYTES = 0`。

## 4. 独立 FP64 宿主数值契约与 12 项先红负控

`scripts/tile-gpu-diff/layernorm_diff.dawn` 独立于工厂与 `tileref` 在 FP64 中从实际上传量化位模式计算参考。所有输入（`x`、`residual`、`gamma`、`beta`）尾部注入 `+Inf` 毒值，输出尾部附 `SENT_ROWS = 64` 行 `-13.0` 哨兵并逐 lane 核验输入只读与哨兵零损坏。

- **Exact 精确层（`tolerance = 0.0`，0 ULP）**：
  - **E1 对称零均值与精确 `beta` 偏置**：偶数 `dim`，`h = (-1)^j`、`eps = 3.0`、`gamma = 1.0`、`beta = 0.25`，精确输出 `(-1)^j * 0.5 + 0.25`；
  - **E2 非 2 的幂非零均值尾列 `-mean` 证人**：在 `dim in {3, 255, 257, 768, 1539}` 构造常数行 `h = 4.0` 与均值 `4.0` 交替行 `4.0 + (-1)^j`（奇数末列补 `4.0`），缺失 `lt_i(cols, dim)` 尾列掩码会令尾列 `-4.0` 平方炸毁方差；
  - **E3 大均值平移灾难抵消证人**：在单块与多块形状上用 `F32` `C = 10000.0`（及 `BF16` `C = 1024.0`）构造 `h_j = C + (-1)^j`、`eps = 3.0`、`gamma = 1.0`、`beta = 0.0`，精确输出 `(-1)^j * 0.5`，专杀单趟 `E[x^2] - E[x]^2`；
  - **E4 跨块异均值 Chan-Welford 合并项证人**：在多块形状（`dim = 2048/3072/4096`）令前半有效列全为 `0.0`、后半有效列全为 `2.0`，各块内方差恒为 `0`，全部方差 `var = 1.0` 均来自块间项 `delta^2 * (n_a * n_b / n)`；
  - **E5 零行、残差消去、F16 平方溢出防护与精确 `sqrt + div` 探针**：覆盖 `res = -x` 消去、`F16` `h = +/- 256.0` 平方不溢出，以及 `dim = 256` 上 32 组精确 `sqrt + div` 逐位区分度探针。
- **General 容差层（预登记包络）**：固定种子全尾数随机量化输入（含零均值与大平移分布），`F32` 输出使用预登记包络 `E_rel = 6 * (g_N + 8 * u)`（`u = 2^-24`，`g_N = N * u / (1 - N * u)`，`E = E_rel * |r| + 1e-6`），窄输出 `BF16`/`F16` 校验单调舍入区间 `[lo_d, hi_d]`。
- **12 项先红负控（11 项设备变异 + 1 项静态类型/域拒绝）**：`ln-drop-mean`、`ln-naive-ex2-var`、`ln-drop-var-tail-mask`、`ln-drop-welford-cross-term`、`ln-div-padded-d`、`ln-drop-eps`、`ln-drop-gamma`、`ln-drop-beta`、`ln-drop-residual`、`ln-use-rsqrt`、`ln-out-roundup` 与 `ln-type-rejections`。

## 5. 冷 L2 有效带宽对账口径与三卡实测台账

`scripts/layernorm-bench/`（位于 `TILE_PATHS` 之外）采用与 N3 相同的有效带宽口径：

- `B_eff = rows * dim * (sizeof(D) * (2 if fused else 1) + sizeof(O)) + dim * 4 * (2 if has_beta else 1)`，`eff_bw_gbs = B_eff / (median_sec * 1e9)`；
- 每次采样前清空 `2 * L2_cache_size`，15 轮交错配对中位数对比 PyTorch `F.layer_norm` 与急切 `F.layer_norm(x + residual, ...)`，覆盖 `rows = 4096`、`dim in {768, 1024, 3072, 4096, 5120, 8192, 12288}` 及 `BF16 -> BF16` / `BF16 -> F32` 纯与融合双入口。

三卡按家族增量录账（`scripts/tile-gpu-diff/ledgers/<arch>/layernorm.txt`，`af653482832a`，`tileiras 13.5.37`，全 84 组跨卡配置 `LOCAL_SIZE_BYTES = 0`）与冷 L2 实测汇总如下：

| 架构 | 驱动 / 台账摘要 | `LOCAL_SIZE_BYTES = 0` | 纯 `BF16->BF16` 峰值有效带宽 | 融合 `BF16->BF16` 峰值有效带宽 | 融合 `BF16->F32` 峰值有效带宽（对比 PyTorch） |
|---|---|---|---|---|---|
| `sm_100` (B200) | `580.159.04` / `pass` (`exact=48 tolerance=28`) | 28/28 全为 0 | `671.1 GB/s` (`dim=12288`) | `850.2 GB/s` (`dim=12288`) | `1087.6 GB/s` (`dim=8192`, `1.34x`) |
| `sm_90` (H200) | `580.95.05` / `pass` (`exact=48 tolerance=28`) | 28/28 全为 0 | `599.1 GB/s` (`dim=12288`) | `761.6 GB/s` (`dim=8192`) | `976.0 GB/s` (`dim=8192`, `1.47x`) |
| `sm_86` (RTX 3080) | `617.42` / `pass` (`exact=48 tolerance=28`) | 28/28 全为 0 | `614.7 GB/s` (`dim=768`, `1.25x`) | `407.2 GB/s` (`dim=8192`, `2.60x`) | `463.8 GB/s` (`dim=768`, `4.51x`；`dim=4096` 达 `7.06x`) |

## 6. 不做的事项与理由

- **不修改 `packages/tileir/`、`std/gpu.dawn`、`std/narrow.dawn`、`runtime/c/` 与 `.github/workflows/*.yml`**：现有 `trace4`/`trace5`/`trace6`、`cells`、`coord`、`lt_i`、`select`、`d_range`、`sqrt`/`div` 与 `store_sub` 已完整表达 N10 全部算法。
- **不在首刀引入双输出 `residual_out`（7 参数 `trace7`）**：保持与 N3 `fused_rmsnorm_record` 一致的单 `Out` 契约与零后端改动边界。
- **不做 LayerNorm 反向核、AdaLN 调制变体、GroupNorm/BatchNorm 或 `dim > 16384` 跨 CTA 归约**：张量几何与跨块归约契约不同，另立里程碑。
- **不默认替换近似 `rsqrt`、不启用 FTZ、不改动既有 F64 `layer_norm` 与 N3 `rmsnorm_*` golden**：保持精确 IEEE 754 合同与既有资产零漂移。
