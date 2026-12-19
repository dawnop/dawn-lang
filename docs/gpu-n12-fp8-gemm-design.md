# GPU N12：FP8（`E4M3`）Block-Scaled Tensor Core GEMM 核与三卡契约

> 状态：**current**。本文承接 [GPU N2：BF16 GEMM 核与三卡对账](gpu-n2-gemm-plan-design.md) 与 [GPU N6：Block-Scaled MMA（`mmaf_scaled`）与硬件架构墙](gpu-n6-scaled-mma-design.md)，定义面向 Hopper 与 Blackwell 2 倍算力台阶的双轨 FP8 块缩放矩阵乘核：`fp8_block_gemm_record`（DeepSeek-V3 `1x128`/`128x128` 块缩放，覆盖 `sm_90` 与 `sm_100`）与 `fp8_mxfp8_gemm_record`（OCP MXFP8 硬件 `mma_scaled`，`sm_100` 独占），以及对应的两级 `arch_floors` 门禁语义、独立 FP64 宿主数值契约、12 项负控与三卡冷 L2 TFLOPS 对账口径。

## 1. 目标与零后端改动边界

在 Hopper（`sm_90`）与 Blackwell（`sm_100`）GPU 上，FP8（`f8E4M3FN`）Tensor Core 峰值算力达到 BF16 的 2 倍，但直接使用单一全局张量缩放（per-tensor scaling）在 LLM 激活异常值下容易精度退化，且 Hopper FP8 WGMMA 硬件累加器仅保留 14 位尾数。

N12 在**零修改 `packages/tileir/`、`std/gpu.dawn`、`std/narrow.dawn`、`runtime/c/` 与 `.github/workflows/*.yml`** 的前提下，将工厂驻留于 `scripts/tile-golden/families/fp8_gemm/kernels.dawn`（经 L0-b 按家族独立源码机制登记于 `scripts/tile-gpu-diff/families.json`，保持 `scripts/tile-golden/kernels.dawn` 零改动），采用双轨互补架构交付两个 5 参（`trace5`）生产核工厂：

- **主轨（`fp8_block_gemm_record`，`arch_floor = sm_90`，覆盖 H200 `sm_90` 与 B200 `sm_100`）**：采用 DeepSeek-V3 / DeepGEMM 的 `1x128` 激活缩放 + `128x128` 权重缩放方案；每个 `tk = 128` 内块用零初始化的 `mma(F8E4M3FN, F8E4M3FN, F32)` 计算局部点积 `tile_acc`，随即在 24 位 IEEE FP32 累加器中执行外积缩放提升 `acc = fma(tile_acc, mul(s_a, s_b), acc)`，从根源规避 Hopper 14 位尾数累积截断；
- **附轨（`fp8_mxfp8_gemm_record`，`arch_floor = sm_100`，覆盖 B200 `sm_100`）**：采用 OCP Microscaling（MX v1.0）标准 MXFP8 硬件指令 `mma_scaled`（`F8E4M3FN` 配合每 32 元一个无符号纯指数 `F8E8M0FNU` 块缩放因子），以单 FP32 累加器直接推进内循环，释放 Blackwell 原生 MXFP8 硬件吞吐。

库层保留 `F32`、`BF16`、`F16` 输出抽象；对外面向读者的前端、站点与文档示例遵循 `BF16` / `F32` 呈现约定。既有 N1 至 N11 全部 golden、台账与 `mmaf_scaled_*` 合约保持逐字节不动。

## 2. 双轨数学定义与 Tile IR 零溢出表达

### 2.1 主轨：`fp8_block_gemm_record`（DeepSeek-V3 `1x128` + `128x128`）

设输入 `A: [M, K]`（`F8E4M3FN`）、`B: [K, N]`（`F8E4M3FN`），块缩放粒度固定 `BK_SCALE = 128`、`BN_SCALE = 128`，令 `k_blocks = ceil_div(K, 128)`、`n_blocks = ceil_div(N, 128)`：

- `SA: [M, k_blocks]`（`F32`）：激活逐行每 128 个 K 元素一个 FP32 缩放因子；
- `SB: [k_blocks, n_blocks]`（`F32`）：权重每 `128x128` 块一个 FP32 缩放因子；
- `Out: [M, N]`（`O in {F32, BF16, F16}`）。

对任意 `(i, j) in [0, M) x [0, N)`：

```text
Out[i, j] = cast_out(
  sum_{kb = 0}^{k_blocks - 1}
    (SA[i, kb] * SB[kb, j / 128]) *
    sum_{p = 0}^{min(128, K - 128 * kb) - 1} (f32(A[i, 128 * kb + p]) * f32(B[128 * kb + p, j]))
)
```

5 参 `trace5` 视图与分块约束：

- `tm in {64, 128, 256}`，`tn in {64, 128}`（必须整除 `BN_SCALE = 128`），`tk == 128`；
- `a`: `In(F8E4M3FN, cells([M, K], [tm, 128], along = [Axis(0), Free], pad = PadZero))`；
- `b`: `In(F8E4M3FN, cells([K, N], [128, tn], along = [Free, Axis(1)], pad = PadZero))`；
- `sa`: `In(F32, cells([M, k_blocks], [tm, 1], along = [Axis(0), Free], pad = PadZero))`；
- `sb`: 当 `tn == 128` 时用 `along = [Free, Axis(1)]` 直接 `load_at(sb, [kb])`；当 `tn == 64`（`128 / tn == 2`）时用 `along = [Free, Free]` 与 `sb_col = idx_div(block_id(1), idx_const(2))` 执行 `load_at(sb, [kb, sb_col])`，规避 `Grouped(1, 2)` 在奇数 `ceil_div(N, 64)` 网格下被拒的限制；
- `out`: `Out(out_dt, cells([M, N], [tm, tn]))`。

**寄存器与 `LOCAL: 0 / STACK: 0` 预算**：主轨在 `fma(tile_acc, mul(s_a, s_b), acc)` 处同时活跃 `tile_acc` 与 `acc` 两个 `[tm, tn]` FP32 瓦片。默认选择 **`128x64x128`**（双累加器 64 KiB 寄存器、`A` 16 KiB + `B` 8 KiB = 24 KiB SMEM），在 `sm_90` 与 `sm_100` 上稳定满足 `LOCAL: 0, STACK: 0` 且保留充裕占用率；非整除尾块（任意 `M, N, K`）通过 `PadZero` 自动补 `0.0` 并由输出视图硬件裁剪，无需显式分支掩码。

### 2.2 附轨：`fp8_mxfp8_gemm_record`（OCP MXFP8 `mma_scaled`，`sm_100` 独占）

设输入 `A: [M, K]`（`F8E4M3FN`）、`B: [K, N]`（`F8E4M3FN`），硬件块大小固定 `V = 32`，令 `ks_total = ceil_div(K, 32)`、`ks_tile = tk / 32`（`tk` 为 2 的幂且 `tk >= 32`）：

- `a`: `In(F8E4M3FN, cells([M, K], [tm, tk], along = [Axis(0), Free], pad = PadZero))`；
- `b`: `In(F8E4M3FN, cells([K, N], [tk, tn], along = [Free, Axis(1)], pad = PadZero))`；
- `sa`: `In(F8E8M0FNU, cells([M, ks_total], [tm, ks_tile], along = [Axis(0), Free], pad = PadZero))`；
- `sb`: `In(F8E8M0FNU, cells([ks_total, N], [ks_tile, tn], along = [Free, Axis(1)], pad = PadZero))`；
- `out`: `Out(out_dt, cells([M, N], [tm, tn]))`。

内循环仅维护单个 `[tm, tn]` FP32 累加器：`acc = mma_scaled(load_at(a, [kb]), load_at(b, [kb]), acc, load_at(sa, [kb]), load_at(sb, [kb]))`，默认计划取 `128x128x128`（`ks_tile = 4`）。对于非对齐尾块，`F8E8M0FNU` 的 `PadZero` 填充位模式 `0x00 = 2^-127`（有限正数、绝非 `0xFF = NaN`），与 `F8E4M3FN` 越界填充 `0.0` 相乘精确得 `0.0`，杜绝 `0 * NaN = NaN` 污染。

## 3. 两级 `arch_floors` 架构墙与三卡门禁语义

严格延续 `scripts/tile-gpu-diff/run.sh` 的两级硬件地板，绝不把 `SKIP` 冒充 `PASS`：

| 目标架构 | 主轨 `fp8_block_gemm_record`（`arch_floor = sm_90`） | 附轨 `fp8_mxfp8_gemm_record`（`arch_floor = sm_100`） |
| --- | --- | --- |
| `sm_86`（RTX 3080） | 装配拒绝负控（`tileiras --gpu-name sm_86` 必须报 `rc = 5` `unsupported type 'f8E4M3FN'`）+ 显式 `SKIP` | 装配拒绝负控（`rc = 5`）+ 显式 `SKIP` |
| `sm_90`（H200） | 完整 FP64 Oracle + 全部主轨设备负控 + `LOCAL: 0, STACK: 0` | 装配拒绝负控（`tileiras --gpu-name sm_90` 必须报 `rc = 5` `unsupported type 'f8E8M0FNU'`）+ 显式 `SKIP` |
| `sm_100`（B200） | 完整 FP64 Oracle + 全部主轨设备负控 + `LOCAL: 0, STACK: 0` | 完整 FP64 Oracle + 全部附轨设备负控 + `LOCAL: 0, STACK: 0` |

## 4. 8 组 Golden、独立 FP64 Oracle 与 12 项负控

### 4.1 8 组 Golden

| # | Golden 名称 | 轨道 | 形状 `(M, N, K)` | 输出 | 装配地板 | 覆盖重点 |
| --- | --- | --- | --- | --- | --- | --- |
| G1 | `fp8_blk_gemm_sq_f32` | 主轨 DeepSeek | `(128, 128, 256)` | `F32` | `sm_90` | 多 K 块与 `tn = 64` 共享 N-scale（`idx_div(block_id(1), 2)`） |
| G2 | `fp8_blk_gemm_tn128_bf16` | 主轨 DeepSeek | `(256, 256, 512)` | `BF16` | `sm_90` | 显式 `tn = 128` 计划（`sb` 沿 `Axis(1)` 直连）与 BF16 输出 |
| G3 | `fp8_blk_gemm_tail_f32` | 主轨 DeepSeek | `(131, 195, 259)` | `F32` | `sm_90` | 全三轴非对齐尾块（奇数 N 网格 `ceil_div(195, 64) = 4`、奇数 K 块） |
| G4 | `fp8_blk_gemm_longk_f32` | 主轨 DeepSeek | `(64, 64, 2048)` | `F32` | `sm_90` | 16 个 K 块长规约，E2 Hopper 14 位尾数截断防线专项见证 |
| G5 | `fp8_blk_gemm_llm_bf16` | 主轨 DeepSeek | `(1024, 4096, 4096)` | `BF16` | `sm_90` | 真实 LLM 投影几何（`k_blocks = 32, n_blocks = 32`） |
| G6 | `fp8_mxfp8_gemm_sq_f32` | 附轨 MXFP8 | `(128, 128, 256)` | `F32` | `sm_100` | 硬件 `mma_scaled` 多 K 块（`tk = 128, ks_tile = 4`） |
| G7 | `fp8_mxfp8_gemm_tail_f32` | 附轨 MXFP8 | `(131, 195, 259)` | `F32` | `sm_100` | 全三轴非对齐尾块，严验 `f8E8M0FNU` `PadZero = 2^-127` 无 NaN |
| G8 | `fp8_mxfp8_gemm_llm_bf16` | 附轨 MXFP8 | `(1024, 4096, 4096)` | `BF16` | `sm_100` | B200 LLM 投影几何与 BF16 输出 |

### 4.2 独立 FP64 Oracle（`scripts/tile-gpu-diff/fp8_gemm_diff.dawn`）

所有参考均直接从量化后的 `F8E4M3FN` / `F8E8M0FNU` / `F32` 位模式在 FP64 中独立重构，输入输出前后附 64 行哨兵核验只读缓冲零篡改与零越界写：

- **E1（Exact 0-ULP 二进块缩放）**：`A, B` 取精确二进值，各 K/N 块赋予互异 2 的幂次缩放因子，要求 `F32` 输出 `max-error = 0.0`（0 ULP）；
- **E2（Exact 0-ULP Hopper 14 位尾数截断防线探针，`K = 2048`）**：K 块 0 贡献精确 `2^18 = 262144.0`，后续 15 个 K 块各贡献精确 `+1.0`，总和 `262159.0`（需要 19 位有效尾数）；外层 FP32 累加精确命中 `262159.0`（0 ULP），任何 14 位截断或未重置 MMA 累加器都会产生 `>= 15.0` 的大误差；
- **E3（Exact 0-ULP 尾块毒值隔离）**：对 `M = 131, N = 195, K = 259` 的尾区灌入 `0x7F`（`NaN`）与 `448.0` 毒值，验证 `PadZero` 严格隔离；
- **E4（General 多尺度全尾数随机样本）**：固定种子 `F8E4M3FN` 样本配极端多尺度 `sa, sb`（跨 `2^-4` 至 `2^4`），按绝对能量包络 `E = max(1e-4, 2e-4 * abs_sum)` 检验 `F32`，按单调 `[round_bf16(r - E), round_bf16(r + E)]` 检验 `BF16`。

### 4.3 12 项负控清单

1. `fp8-blk-drop-sa`（设备 `sm_90`/`sm_100`）：主轨漏乘 `s_a`；
2. `fp8-blk-drop-sb`（设备 `sm_90`/`sm_100`）：主轨漏乘 `s_b`；
3. `fp8-blk-no-reset-mma`（设备 `sm_90`/`sm_100`）：主轨未重置 `mma` 累加器，直接传入未缩放 `acc`；
4. `fp8-blk-bad-k-scale-idx`（设备 `sm_90`/`sm_100`）：主轨 `sa`/`sb` 固定读 `kb = 0`；
5. `fp8-blk-bad-sb-n-idx`（设备 `sm_90`/`sm_100`）：`tn = 64` 时 `sb_col` 误用 `block_id(1)` 替代 `block_id(1) / 2`；
6. `fp8-blk-swap-ab`（设备 `sm_90`/`sm_100`）：主轨对调 `ta` 与 `tb`；
7. `fp8-mxfp8-swap-scales`（设备 `sm_100`）：附轨 `mma_scaled` 对调 `sa` 与 `sb`；
8. `fp8-mxfp8-bad-k-scale`（设备 `sm_100`）：附轨 `sa` 固定读 `kb = 0`；
9. `fp8-arch-refuse-sm86`（架构门）：`tileiras --gpu-name sm_86` 装配双轨必须 `rc = 5`；
10. `fp8-mxfp8-refuse-sm90`（架构门）：`tileiras --gpu-name sm_90` 装配 MXFP8 必须 `rc = 5`；
11. `fp8-mxfp8-bad-block`（静态域拒绝）：非法 `tk` 或非 2 的幂 `ks_tile` 录制期拒绝；
12. `fp8-invalid-plan-reject`（静态域拒绝）：非法 `tn`（不整除 128）、`tk != 128`（主轨）或非正维度录制期拒绝。

## 5. 三卡实测台账与冷 L2 TFLOPS 汇总

三卡按家族增量录账（`scripts/tile-gpu-diff/ledgers/<arch>/fp8_gemm.txt`，`af653482832a`，`tileiras 13.5.37`）与冷 L2 TFLOPS 实测如下。主轨 `128x64x128` 在 `sm_90` 与 `sm_100` 全部 6 组 16 字节对齐形状上均为 `LOCAL_SIZE_BYTES = 0`（全三轴非对齐 `4097x4095x4093` 因非对齐 FP8 步幅触发 `tileiras` 标量回退，产生 `4832 B` / `5128 B` 局部栈）；附轨 MXFP8 在 `sm_100` 全 7 组形状（含非对齐 `4097x4095x4093`）均严格为 `LOCAL_SIZE_BYTES = 0`：

| 设备 | 架构 | 驱动 / `tileiras` | 主轨台账 | 附轨台账 | 冷 L2 峰值有效 TFLOPS（对比 N2 BF16 / `torch._scaled_mm`） |
| --- | --- | --- | --- | --- | --- |
| NVIDIA RTX 3080 | `sm_86` | `617.42` / `13.5.37` | `skipped:arch_floor@sm_90`（`rc=5` 拒收已证） | `skipped:arch_floor@sm_90`（`rc=5` 拒收已证） | 不适用（硬件无 FP8 Tensor Core） |
| NVIDIA H200 | `sm_90` | `580.95.05` / `13.5.37` | `pass`（`block:exact=8 tolerance=5`，6/6 负控硬红） | `SKIP`（`refused-rc5` 拒收已证） | 主轨峰值 `325.6 TFLOPS`（`llm_gate_4096x14336x4096`，`0.50x` BF16 / `0.23x` `pt_fp8`） |
| NVIDIA B200 | `sm_100` | `580.159.04` / `13.5.37` | `pass`（`block+mxfp8:exact=12 tolerance=8`，8/8 负控硬红） | `pass`（同左，7/7 形状零溢出） | 主轨峰值 `898.3 TFLOPS`（`llm_down`，`0.88x` BF16）；附轨 MXFP8 峰值 `1932.9 TFLOPS`（`llm_gate`，`1.65x` BF16；`sq_8192` 达 `1920.9 TFLOPS` / `2.25x` BF16；非对齐尾块 `4.22x` BF16） |

## 6. 不做的（理由）

1. **不在 N12 中融合在线量化核（`BF16 -> F8E4M3FN + SA/SB`）**：在线逐行归约量化应与 GEMM 解耦，便于同一量化张量复用于 Q/K/V 或 gate/up 多个投影。
2. **不在 N12 中混入 `F8E5M2` 混合操作数或 `FP4`（`F4E2M1FN`）**：`mma_scaled` 要求左右操作数同型，`FP4` 4-bit 打包布局属独立低比特专题。
3. **不在 `sm_86` 上软件解包模拟 FP8**：坚守硬件能力真实契约，`sm_86` 通过精确装配拒绝与显式 `SKIP` 守护边界。
4. **不改动既有 N1 至 N11 golden、台账、`packages/tileir/`、`std/`、`runtime/c/` 与 `.github/workflows/*.yml`**。
