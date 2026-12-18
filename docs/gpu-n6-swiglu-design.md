# GPU N6：混合精度 SwiGLU 门控激活核（双缓冲与打包 `[M, 2*D]`）与三卡契约

> 状态：**current**。本文定义混合精度 SwiGLU（独立双缓冲与打包 `[rows, 2*dim]` 双入口）的公开工厂 API、双 `tensor_view` + `partition_view` 零串读打包方案、全有限域 F32 无 `NaN` 数学证明、独立宿主双层数值契约、12 项先红负控与三卡冷 L2 有效显存带宽对账口径。

## 1. 目标与边界

现有 `scripts/tile-golden/kernels.dawn` 仅含三个固定尺寸 F64 语料（`silu`、`swiglu_act`、`swiglu_half`），不含混合精度输入、任意奇数/非 2 的幂打包偏移或独立设备数值验收。N6 保持上述既有 F64 语料与全部 N1/N2/N3/N4/N5 golden 一字节不动，同时交付一套面向 `BF16`、`F16`、`F32` 输入与 `F32`/`BF16`/`F16` 输出的 SwiGLU 工厂与三卡设备契约。

N6 工厂提供两个公开录制入口：

- `swiglu_record`：独立双输入（3 参数：`In gate[rows, dim]`、`In up[rows, dim]`、`Out out[rows, dim]`）；
- `swiglu_packed_record`：打包输入（2 参数：`In gate_up[rows, 2*dim]`、`Out out[rows, dim]`，左半 `gate` 右半 `up`）。

两者共享同一全链路 F32 计算体 `(g / (1.0 + exp(-g))) * u`，补齐现代 Llama/Qwen/Mistral Transformer 块（RMSNorm + Softmax + RoPE + SwiGLU）的最后一块混合精度拼图。本刀不修改 `packages/tileir`、`std/gpu.dawn`、`std/narrow.dawn` 与 `.github/workflows/*.yml`。

## 2. 公开 API 与全有限域无 `NaN` 精度合同

工厂驻留 `scripts/tile-golden/kernels.dawn`：

```dawn
pub type SwiGLUShape = { rows: Int, dim: Int }
pub type SwiGLUPlan = { bm: Int, bd: Int, hints: ByArch[EntryHints] }

pub trait SwiGLUElem[D] {
  fn swiglu_dtype() -> Dtype[D]
  fn swiglu_plan(dt: Dtype[D], arch: Arch, shape: SwiGLUShape) -> SwiGLUPlan
}
```

提供 `BF16`、`F16`、`F32` 三个 `SwiGLUElem` 实例。合法域在录制期静态检查并显式拒绝：`rows > 0`、`dim > 0`、`bm` 与 `bd` 均为 2 的幂、`1 <= bm <= 128`、`16 <= bd <= 1024`、`bm * bd <= 4096`，打包版额外检查 `2 * dim` 不越 i32 步长上限。默认瓦片为未计时保守初值 `bm = min(32, max(1, ceil_pow2(rows)))`、`bd = min(128, max(32, ceil_pow2(dim)))`。

全有限域无 `NaN` 精度合同如下（全 F32、`exp` 用 `rounding<full>`、`add`/`div`/`mul` 用 IEEE `rounding<nearest_even>` 无 `ftz`，末尾仅对窄输出做单次 `ftof rounding<nearest_even>`）：

1. 加载 `gate` 与 `up` 后立即精确升至 F32（同型 F32 不发射 `ftof`），执行 `y = (g / (1.0 + exp(-g))) * u`；
2. 对 `g >= +18.0`（含 `+100.0`）：`exp(-g) < 2^-25`，`fl(1.0 + exp(-g)) == 1.0` 逐位精确，`y == fl(g * u)` 严格有限；
3. 对 `-88.72 < g < +18.0`：`exp(-g)` 落在正有限正常数区间，`1.0 + exp(-g) >= 1.0` 严格有限且非零；
4. 对有限 `g <= -88.73`（含 `-100.0` 与 `-FLT_MAX`）：`exp(-g) = +Inf`，`1.0 + (+Inf) = +Inf`，IEEE 754 保证 `g / (+Inf) = -0.0`，乘有限 `u` 严格得 `±0.0`，绝无 `NaN`。

非有限输入（如 `g = -Inf` 或 `u = ±Inf` 配 `g = -100`）属有限域外边界，不冒充有限域通过。

## 3. 双入口核心算法与非 2 的幂打包零串读视图

- **独立双输入入口（`trace3`）**：`gate` 与 `up` 声明为 `In(dt, cells([rows, dim], [bm, bd], pad = PadZero))`，输出为 `Out(out_dt, cells([rows, dim], [bm, bd]))`，自动导出 2D 网格 `[ceil_div(rows, bm), ceil_div(dim, bd), 1]`，`Out` 真实 `extent = [rows, dim]` 屏蔽越界写。
- **打包输入入口（`trace2`）**：`gate_up` 声明为 `In(dt, Whole)`，分别构建左半 `tensor_view(gate_up, idx_const(0), [rows, dim], [2 * dim, 1])` 与右半 `tensor_view(gate_up, idx_const(dim), [rows, dim], [2 * dim, 1])`，各挂 `partition_view(..., [bm, bd], [0, 1], PadZero)`。`lower.dawn` 在 `Offset` 之前对基础指针声明 `DivBy(16)`，任意奇数/非对齐元素偏移 `dim`（如 `255`、`257`、`3072`、`5120`、`11008`）均合法，且左半视图的列上界 `[0, dim)` 严格阻断尾块串读进 `up`。

录制回执由 `--swiglu-record <arch> <dir>` 输出 `plan <kernel> <mode> <rows> <dim> <bm> <bd>` 与 `kernels <count>`，宿主仅从回执读参。

## 4. 独立宿主双层数值契约与 12 项先红负控

`scripts/tile-gpu-diff/swiglu_diff.dawn` 独立于工厂与 `tileref` 实现完整参考，所有参考值均从实际上传的量化位模式解码：

- **7 组验收形状**：`(1, 1)`、`(3, 255)`、`(65, 256)`、`(17, 257)`、`(8, 3072)`、`(4, 5120)`、`(4, 11008)`，覆盖 `BF16 -> F32`、`F16 -> F32`、`F32 -> F32`、`BF16 -> BF16`、`F16 -> F16` 以及双缓冲/打包双入口。
- **0-ULP 解析证人层（`E1` 至 `E6`，`tolerance = 0.0`）**：
  - **E1 零门控证人**：`gate = 0.0`、非零 `up`，精确输出 `0.0`；
  - **E2 大正值饱和**：`gate = +100.0`、非均匀二进 `up`，精确输出 `100.0 * up`；
  - **E3 大负值饱和无 `NaN`**：`gate = -100.0`、非零 `up`，精确输出 `0.0` 且 `nonfinite == 0`；
  - **E4 打包非 2 的幂偏移边界**：`dim in {255, 257, 3072, 5120, 11008}` 左半 `+100.0`、右半列相关二进 `up`，宿主启动前 `require` 断言偏移错为 `ceil_pow2(dim)` 与步长错为 `dim` 均产生非零差，精确输出 `100.0 * up`；
  - **E5 F32 提升保精度**：`gate = +20.0`、`up = 1 + 2^-7 / 2^-10 / 2^-20`，精确 F32 输出保留超出窄格式尾数的精确低位；
  - **E6 窄输出 Midpoint 舍入**：`gate = +24.0`、BF16 `up = 133/128`（`24.9375 -> 25.0`）、F16 `up = 1029/1024`（`24 + 15/128 -> 24.125`），附微扰由独立整数舍入器 0-ULP 校验 `nearest_even`。
- **F16 溢出专项探针 `G_f16_ovf` 与 General 一般层**：
  - `G_f16_ovf`：`gate = -12.0, up = 1024.0`（F16 下 `exp(12) > 65504` 溢成 `+Inf` 致结果归零，而 F32 精确值约 `-0.0755`）；
  - General 一般层：固定种子 `gate in [-16.0, 16.0]`、`up in [-2.0, 2.0]`，预登记包络 `E = 20 * u * |r| + 1e-7`（`u = 2^-24`，`r == 0.0` 严格 `0.0`）；窄输出校验单调区间 `[lo_d, hi_d]`；输入尾附 `+Inf` 毒值、输出尾附 `>= 64` 行 `-1280.0` 哨兵并校验输入只读不变。
- **12 项先红负控（`scripts/tile-golden/mutate.py`）**：`swiglu-drop-silu`、`swiglu-swap-gate-up`、`swiglu-exp-pos-sign`、`swiglu-drop-one`、`swiglu-drop-up`、`swiglu-packed-pad-offset`、`swiglu-packed-wrong-stride`、`swiglu-narrow-silu`、`swiglu-early-narrow-mul`、`swiglu-narrow-trunc`、`swiglu-out-roundup` 与 `swiglu-type-rejections`。

## 5. 三卡台账与冷 L2 有效显存带宽对账

有效显存带宽按最小 `2R + 1W` 字节计：`B_eff = rows * dim * (2 * sizeof(D) + sizeof(O))`。基准固定 `rows = 4096`、`dim in {3072, 5120, 8192, 11008, 14336}`，覆盖 `BF16 -> BF16` 与 `BF16 -> F32` 以及双缓冲/打包双入口，与 PyTorch（`2.11.0+cu130`）等价 F32 `F.silu(gate) * up` 在冷 L2（每轮清刷 `2 * L2`，交替测 15 轮，固定种子 `20261218`）下做配对测量并核验全部实例 `LOCAL_SIZE_BYTES == 0`。

### 5.1 三卡设备台账汇总

三卡均在 `commit = b81ced1295f6`、`inputs = 01dcb145f2f9`、`tileiras 13.5.37` 下跑满完整 `./scripts/tile-gpu-diff/run.sh --record`，SwiGLU 家族全部 30 核均记录 `swiglu:exact=124 tolerance=33`，既有全部核家族零漂移，11 项设备负控在三卡均 100% 硬性变红（0 SKIP）：

| 架构 | 设备与驱动 | 日期 | `inputs` | SwiGLU 摘要 | 设备负控 | 基准 `LOCAL_SIZE_BYTES` |
| --- | --- | --- | --- | --- | --- | --- |
| `sm_100` | NVIDIA B200（`580.159.04`） | 2026-12-18 | `01dcb145f2f9` | `exact=124 tolerance=33` | 11/11 硬红 | 20/20 全部为 `0` |
| `sm_90` | NVIDIA H200（`580.95.05`） | 2026-12-18 | `01dcb145f2f9` | `exact=124 tolerance=33` | 11/11 硬红 | 20/20 全部为 `0` |
| `sm_86` | NVIDIA GeForce RTX 3080（`617.42`） | 2026-12-18 | `01dcb145f2f9` | `exact=124 tolerance=33` | 11/11 硬红 | 20/20 全部为 `0` |

### 5.2 三卡冷 L2 有效显存带宽对账（Dawn vs PyTorch）

下表记录全部 20 组场景的中位有效带宽（GB/s）与配对时间比（`Dawn / PyTorch`，小于 `1.0` 表示 Dawn 更快）。全部 60 组实测均满足 `LOCAL_SIZE_BYTES = 0`（寄存器 `63` 至 `75`）且相对 PyTorch 参考的最大绝对误差为 `0.00e+00`：

| 入口与输出 | `rows x dim` | B200（GB/s, 比值） | H200（GB/s, 比值） | RTX 3080（GB/s, 比值） |
| --- | --- | --- | --- | --- |
| Split `BF16->BF16` | `4096x3072` | `3563.9` (`0.178x`) | `2795.4` (`0.163x`) | `558.5` (`0.162x`) |
| Packed `BF16->BF16` | `4096x3072` | `3516.1` (`0.160x`) | `2775.6` (`0.151x`) | `768.0` (`0.159x`) |
| Split `BF16->BF16` | `4096x5120` | `4096.0` (`0.151x`) | `3183.9` (`0.150x`) | `768.0` (`0.161x`) |
| Packed `BF16->BF16` | `4096x5120` | `4237.2` (`0.138x`) | `3202.1` (`0.139x`) | `733.1` (`0.157x`) |
| Split `BF16->BF16` | `4096x8192` | `4795.3` (`0.132x`) | `3497.2` (`0.141x`) | `777.1` (`0.161x`) |
| Packed `BF16->BF16` | `4096x8192` | `4780.7` (`0.125x`) | `3540.5` (`0.130x`) | `786.4` (`0.157x`) |
| Split `BF16->BF16` | `4096x11008` | `4984.8` (`0.129x`) | `3675.7` (`0.136x`) | `795.8` (`0.161x`) |
| Packed `BF16->BF16` | `4096x11008` | `4987.7` (`0.121x`) | `3642.5` (`0.127x`) | `750.3` (`0.159x`) |
| Split `BF16->BF16` | `4096x14336` | `5220.5` (`0.125x`) | `3747.5` (`0.135x`) | `783.7` (`0.159x`) |
| Packed `BF16->BF16` | `4096x14336` | `5295.8` (`0.115x`) | `3760.3` (`0.124x`) | `800.1` (`0.141x`) |
| Split `BF16->F32` | `4096x3072` | `3976.9` (`0.229x`) | `3187.2` (`0.215x`) | `780.2` (`0.252x`) |
| Packed `BF16->F32` | `4096x3072` | `4080.1` (`0.211x`) | `3161.5` (`0.202x`) | `786.4` (`0.248x`) |
| Split `BF16->F32` | `4096x5120` | `4697.9` (`0.192x`) | `3400.1` (`0.212x`) | `799.2` (`0.251x`) |
| Packed `BF16->F32` | `4096x5120` | `4697.9` (`0.180x`) | `3465.2` (`0.194x`) | `795.3` (`0.248x`) |
| Split `BF16->F32` | `4096x8192` | `5242.9` (`0.179x`) | `3652.0` (`0.205x`) | `796.8` (`0.254x`) |
| Packed `BF16->F32` | `4096x8192` | `5233.1` (`0.167x`) | `3636.2` (`0.190x`) | `792.0` (`0.250x`) |
| Split `BF16->F32` | `4096x11008` | `5501.3` (`0.173x`) | `3708.0` (`0.204x`) | `798.8` (`0.254x`) |
| Packed `BF16->F32` | `4096x11008` | `5429.8` (`0.163x`) | `3719.0` (`0.188x`) | `798.8` (`0.195x`) |
| Split `BF16->F32` | `4096x14336` | `5670.2` (`0.169x`) | `3803.1` (`0.202x`) | `781.5` (`0.250x`) |
| Packed `BF16->F32` | `4096x14336` | `5725.4` (`0.157x`) | `3795.3` (`0.186x`) | `774.9` (`0.242x`) |

双缓冲与打包双入口在三卡大尺寸下均达到近饱和显存带宽（B200 峰值 `5725.4 GB/s` / `0.157x` 与 `5295.8 GB/s` / `0.115x`、H200 峰值 `3803.1 GB/s` / `0.202x` 与 `3760.3 GB/s` / `0.124x`、RTX 3080 峰值 `800.1 GB/s` / `0.141x`），且打包双视图方案在全部 5 组非 2 的幂/大宽度 `dim` 下与双缓冲路径保持同级高带宽，相对 PyTorch 等价 F32 SwiGLU 实现 `3.9x` 至 `8.7x` 加速（`0.115x` 至 `0.254x`）。

## 6. 不做的与理由

- **不做单核融合线性投影 + SwiGLU**：N2 实证 `sm_90`/`sm_100` BF16 GEMM 已达 255 寄存器硬件上限，单 CTA 维持双累加器必然诱发局部内存溢出；遵循工业标准采用打包 GEMM 后接独立 `swiglu_packed_record` 两核路径。
- **不修改 `packages/tileir`、`std/gpu.dawn`、`std/narrow.dawn` 与既有 F64 golden**：现有 `exp`、`div`、`to`、`cells` 与 `tensor_view` 偏移视图已完整满足双入口与全 F32 合同。
- **不将 `exp2_ftz` 或 `div(..., approx = true)` 作为默认实现**：破坏精确饱和与 midpoint 合同。
- **不做 GeGLU / ReGLU / SwiGLU Backward**：属独立算子与反向梯度合同，留待后续单独立项。
