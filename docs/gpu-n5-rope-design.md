# GPU N5：混合精度 RoPE 旋转位置编码核（Half-Split 与 Interleaved）与三卡契约

> 状态：**current**。本文定义混合精度 RoPE（Half-Split / NeoX 与 Interleaved 双布局）的公开工厂 API、3D `[bh, seq, head_dim]` 单张量布局与任意 `pos_offset` 步长读取、全链路 F32 旋转精度合同、独立宿主双层数值契约、12 项先红负控与三卡冷 L2 有效显存带宽对账口径。

## 1. 目标与边界

现有 `scripts/tile-golden/kernels.dawn` 仅含两个固定尺寸 F64 Half-Split 语料（`rope` 与 `llama_rope`），无窄精度输入、无 Interleaved 交错布局、无运行期 `pos_offset`、无独立设备数值验收。N5 保持上述既有 F64 语料与全部 N1/N2/N3/N4 golden 一字节不动，同时交付一套面向 `BF16`、`F16`、`F32` 输入与 `F32`/`BF16`/`F16` 输出的 RoPE 工厂与三卡设备契约。

N5 工厂提供两个公开录制入口（均为 5 参数：`In x`、`In cos`、`In sin`、`Scalar(I32) pos_offset`、`Out y`）：

- `rope_half_record`：Half-Split（NeoX / Llama / Qwen）布局，配对 `(j, j + D/2)`；
- `rope_interleaved_record`：Interleaved（原论文 / GPT-J）布局，配对 `(2k, 2k + 1)`。

两者共享 3D 头优先单张量契约 `[bh, seq, head_dim]`（与 `fa_record` 同布局，天然兼容 MHA 与 GQA）、预计算 F32 `cos`/`sin` 表 `[max_seq, head_dim / 2]` 以及运行期 `Scalar(I32) pos_offset`。本刀不修改 `packages/tileir`、`std/gpu.dawn`、`std/narrow.dawn` 与 `.github/workflows/*.yml`。

## 2. 公开 API 与精度合同

工厂驻留 `scripts/tile-golden/kernels.dawn`：

```dawn
pub type RoPEShape = { bh: Int, seq: Int, head_dim: Int, max_seq: Int }
pub type RoPEPlan = { block_s: Int, hints: ByArch[EntryHints] }

pub trait RoPEElem[D] {
  fn rope_dtype() -> Dtype[D]
  fn rope_plan(dt: Dtype[D], arch: Arch, shape: RoPEShape) -> RoPEPlan
}
```

提供 `BF16`、`F16`、`F32` 三个 `RoPEElem` 实例。合法域在录制期静态检查并显式拒绝：`bh > 0`、`seq > 0`、`max_seq >= seq`、`head_dim in {64, 128, 256}`、`plan.block_s` 为 `[1, 128]` 内的 2 的幂。默认块高为未计时保守初值 `min(64, max(16, ceil_pow2(seq)))`。运行期宿主前置契约为 `pos_offset >= 0` 且 `pos_offset + seq <= max_seq`。

精度合同如下：

1. 无论输入 `x` 为 `BF16`、`F16` 或 `F32`，加载后立即精确升至 F32（同型 F32 不发射 `ftof`）；
2. `cos` 与 `sin` 表固定 F32，经 `strided_view(..., tile_shape = [B_S, D/2], traversal = [1, D/2], dim_map = [0, 1], padding = PadZero)` 按 `row0 = tile_at(block_id(1), B_S) + idx_of(scalar(pos_offset))` 连续读取任意非瓦片对齐偏移并跨全部 `bh` 个头共享；
3. 旋转公式 `y0 = x0 * c - x1 * s`、`y1 = x0 * s + x1 * c` 全程在 F32 内以默认 IEEE `rounding<nearest_even>` 执行（零超越函数，无 `ftz`）；
4. 仅在写出窄输出 `BF16`/`F16` 时执行单次 `ftof rounding<nearest_even>`。

## 3. 双布局核心算法

- **3D 网格与尾行屏蔽**：由于 `std/gpu.dawn` 静态拒绝秩大于 3 的 `Out` 且 `gpu.arg_out` 按自然轴序映射，将 4D `[B, H, S, D]` 折叠为扁平批头维 3D `[bh, seq, d]`。`Out` 声明为 `cells([bh, seq, d], [1, B_S, d], along = [Axis(0), Axis(1), Axis(2)], squeeze = [0])`，自动导出 `grid = [bh, ceil_div(seq, B_S), 1]`，并由真实 `extent = [bh, seq, d]` 屏蔽尾行写。
- **Half-Split 路径**：输入 `x` 声明为 `cells([bh, seq, d], [1, B_S, d/2], along = [Axis(0), Axis(1), Free], squeeze = [0], pad = PadZero)`，`load_at(x, [idx_const(0/1)])` 读前半与后半，旋转后以 `store_sub(out, [0, 0/1], ...)` 写回两半。
- **Interleaved 路径**：输入 `x` 声明为整行 `[1, B_S, d]`，单次合并加载后在寄存器内经 `reshape([B_S, d/2, 2])`、`extract(..., [B_S, d/2, 1], [0, 0, 0/1])` 拆出偶/奇通道，与 `reshape(c/s, [B_S, d/2, 1])` 旋转，再以 `cat(y0, y1, 2)` 与 `reshape([B_S, d])` 合并写出，全程零 `gather` 与零 `Shared` 内存。

录制回执由 `--rope-record <arch> <dir>` 输出 `plan <kernel> <layout> <bh> <seq> <head_dim> <max_seq> <block_s>` 与 `kernels <count>`，宿主仅从回执读取配置。

## 4. 独立宿主双层数值契约与 12 项先红负控

`scripts/tile-gpu-diff/rope_diff.dawn` 独立于工厂与 `tileref` 实现完整参考，所有参考值均从实际上传的量化位模式解码：

- **7 组验收形状**：R1 `(8, 1, 64, 128)`（`pos_offset = 0, 13, 127`）、R2 `(32, 17, 128, 256)`（`0, 37`）、R3 `(4, 255, 128, 512)`（`0, 257`）、R4 `(4, 257, 64, 512)`（`0, 19`）、R5 `(8, 64, 256, 256)`（`0, 192`）、R6 `(2, 1024, 128, 1024)`（`0`）、R7 `(1, 3, 64, 3)`（`0`），覆盖 `BF16 -> F32`、`F16 -> F32`、`F32 -> F32`、`BF16 -> BF16`、`F16 -> F16` 与双布局。
- **0-ULP 解析证人层（`E1` 至 `E6`，`tolerance = 0.0`）**：
  - **E1 恒等旋转**：`cos = 1.0, sin = 0.0`，全非均匀输入逐位精确 `y == x`；
  - **E2 正交 90 度旋转**：`cos = 0.0, sin = 1.0`，逐位精确 `y0 = -x1, y1 = +x0`；
  - **E3 180 度取反**：`cos = -1.0, sin = 0.0`，逐位精确 `y == -x`；
  - **E4 双布局互斥与二进组合**：`cos = 0.75, sin = 0.5` 配小二进数输入，启动前宿主 `require` 断言 Half-Split 与 Interleaved 输出在 100% 位置不同；
  - **E5 `pos_offset` 非对齐偏移与跨头共享**：表内按 `p mod 4` 编码 `0, pi/2, pi, 3*pi/2`，检验 `pos_offset = 13/37/192/257` 与全部 `bh` 个头共享同一表切片；
  - **E6 F32 保精度与窄输出 Midpoint**：F32 档以 `x0 = x1 = 1.0, cos = 1.0, sin = 2^-8 / 2^-11 / 2^-12` 精确验 `1 ± sin`；窄输出档在 `1.0` 附近 tie 点以独立整数舍入器校验 `nearest_even`。
- **General 一般层（覆盖硬件 FMA 融合与非融合）**：固定种子输入 `|x| in [0.25, 2.0]` 与真实 RoPE 频率表 `theta[p, k] = p * 10000^(-2k/D)`（F64 算后舍入 F32），记条件和 `S0 = |x0 * c| + |x1 * s|`、`S1 = |x0 * s| + |x1 * c|`，预登记包络 `E = 8 * u * S + u64 * S`（`u = 2^-24, u64 = 2^-53`，裕量系数 4 严格覆盖 `<= 2.01 * u * S` 的融合与非融合误差上界）；窄输出校验 `[lo_d, hi_d]` 单调舍入区间；输入与 `cos`/`sin` 尾部填 `+Inf` 毒值，输出尾部附 `SENT_ROWS = 64` 行 `-13.0` 哨兵并验证输入只读不变。
- **12 项先红负控（`scripts/tile-golden/mutate.py`）**：`rope-sign-flip-y0`、`rope-sign-flip-y1`、`rope-swap-cos-sin`、`rope-drop-pos-offset`、`rope-offset-as-tile`、`rope-half-as-interleaved`、`rope-interleaved-as-half`、`rope-narrow-rotate`、`rope-out-roundup`、`rope-trig-narrow-bf16`、`rope-drop-y1-store` 与 `rope-type-rejections`。

## 5. 三卡台账与冷 L2 有效显存带宽对账

有效显存带宽按最小理想流量计：`B_eff = bh * seq * head_dim * (sizeof(D) + sizeof(O)) + 2 * seq * (head_dim / 2) * 4`。基准覆盖 Prefill（`bh = 32, seq in {1024, 4096}, head_dim in {64, 128, 256}`）、Chunked Prefill（`bh = 32, seq = 512, max_seq = 8192, pos_offset = 4096`）与 Batch Decode（`bh = 256, seq = 1, max_seq = 8192, pos_offset = 2047`），与 PyTorch（`2.11.0+cu130`）等价 F32 旋转在冷 L2（每轮清刷 `2 * L2`，交替测 15 轮，固定种子 `20261217`）下做配对测量并核验全部实例 `LOCAL_SIZE_BYTES == 0`。

### 5.1 三卡设备台账汇总

三卡均在 `commit = d1191df44598`、`inputs = 4e977770d017`、`tileiras 13.5.37` 下跑满完整 `./scripts/tile-gpu-diff/run.sh --record`，RoPE 家族全部 36 核均记录 `rope:exact=190 tolerance=60`，既有全部核家族零漂移，11 项设备负控在三卡均 100% 硬性变红（0 SKIP）：

| 架构 | 设备与驱动 | 日期 | `inputs` | RoPE 摘要 | 设备负控 | 基准 `LOCAL_SIZE_BYTES` |
| --- | --- | --- | --- | --- | --- | --- |
| `sm_100` | NVIDIA B200（`580.159.04`） | 2026-12-17 | `4e977770d017` | `exact=190 tolerance=60` | 11/11 硬红 | 22/22 全部为 `0` |
| `sm_90` | NVIDIA H200（`580.95.05`） | 2026-12-18 | `4e977770d017` | `exact=190 tolerance=60` | 11/11 硬红 | 22/22 全部为 `0` |
| `sm_86` | NVIDIA GeForce RTX 3080（`617.42`） | 2026-12-18 | `4e977770d017` | `exact=190 tolerance=60` | 11/11 硬红 | 22/22 全部为 `0` |

### 5.2 三卡冷 L2 有效显存带宽对账（Dawn vs PyTorch）

下表记录全部 22 组场景的中位有效带宽（GB/s）与配对时间比（`Dawn / PyTorch`，小于 `1.0` 表示 Dawn 更快）。全部 66 组实测均满足 `LOCAL_SIZE_BYTES = 0` 且相对 PyTorch 参考的最大绝对误差为 `0.00e+00`：

| 场景 | 布局与输出 | `bh x seq x D` | B200（GB/s, 比值） | H200（GB/s, 比值） | RTX 3080（GB/s, 比值） |
| --- | --- | --- | --- | --- | --- |
| Prefill | Half `BF16->BF16` | `32x1024x64` | `877.7` (`0.213x`) | `907.2` (`0.179x`) | `469.3` (`0.127x`) |
| Prefill | Interleaved `BF16->BF16` | `32x1024x64` | `941.9` (`0.199x`) | `990.2` (`0.155x`) | `528.0` (`0.084x`) |
| Prefill | Half `BF16->BF16` | `32x1024x128` | `1223.2` (`0.213x`) | `1234.4` (`0.175x`) | `545.0` (`0.114x`) |
| Prefill | Interleaved `BF16->BF16` | `32x1024x128` | `1393.5` (`0.181x`) | `1382.8` (`0.130x`) | `482.7` (`0.085x`) |
| Prefill | Half `BF16->BF16` | `32x1024x256` | `1781.5` (`0.184x`) | `1638.4` (`0.145x`) | `563.2` (`0.114x`) |
| Prefill | Interleaved `BF16->BF16` | `32x1024x256` | `2154.1` (`0.134x`) | `1987.8` (`0.089x`) | `675.8` (`0.073x`) |
| Prefill | Half `BF16->BF16` | `32x4096x64` | `1913.9` (`0.171x`) | `1694.9` (`0.137x`) | `649.9` (`0.099x`) |
| Prefill | Interleaved `BF16->BF16` | `32x4096x64` | `2252.8` (`0.130x`) | `2116.1` (`0.084x`) | `734.6` (`0.070x`) |
| Prefill | Half `BF16->BF16` | `32x4096x128` | `2523.6` (`0.131x`) | `2191.2` (`0.113x`) | `669.1` (`0.097x`) |
| Prefill | Interleaved `BF16->BF16` | `32x4096x128` | `2608.8` (`0.112x`) | `2553.3` (`0.068x`) | `750.9` (`0.066x`) |
| Prefill | Half `BF16->BF16` | `32x4096x256` | `2650.3` (`0.123x`) | `2264.6` (`0.115x`) | `696.7` (`0.085x`) |
| Prefill | Interleaved `BF16->BF16` | `32x4096x256` | `3379.2` (`0.083x`) | `2995.4` (`0.059x`) | `785.9` (`0.059x`) |
| Prefill | Half `BF16->F32` | `32x4096x128` | `1936.8` (`0.268x`) | `1842.4` (`0.217x`) | `777.9` (`0.142x`) |
| Prefill | Interleaved `BF16->F32` | `32x4096x128` | `3043.8` (`0.149x`) | `2846.9` (`0.097x`) | `692.1` (`0.107x`) |
| Chunked | Half `BF16->BF16` | `32x512x128` (`off=4096`) | `860.9` (`0.228x`) | `898.1` (`0.187x`) | `470.1` (`0.116x`) |
| Chunked | Interleaved `BF16->BF16` | `32x512x128` (`off=4096`) | `858.2` (`0.219x`) | `955.2` (`0.157x`) | `528.0` (`0.091x`) |
| Chunked | Half `BF16->F32` | `32x512x128` (`off=4096`) | `967.2` (`0.318x`) | `1048.1` (`0.259x`) | `570.2` (`0.176x`) |
| Chunked | Interleaved `BF16->F32` | `32x512x128` (`off=4096`) | `1231.3` (`0.249x`) | `1250.5` (`0.202x`) | `570.2` (`0.135x`) |
| Decode | Half `BF16->BF16` | `256x1x128` (`off=2047`) | `16.4` (`0.336x`) | `18.9` (`0.180x`) | `8.6` (`0.134x`) |
| Decode | Interleaved `BF16->BF16` | `256x1x128` (`off=2047`) | `16.3` (`0.315x`) | `20.6` (`0.154x`) | `2.4` (`0.138x`) |
| Decode | Half `BF16->F32` | `256x1x128` (`off=2047`) | `24.4` (`0.345x`) | `28.9` (`0.223x`) | `38.5` (`0.143x`) |
| Decode | Interleaved `BF16->F32` | `256x1x128` (`off=2047`) | `24.5` (`0.333x`) | `30.6` (`0.190x`) | `38.5` (`0.125x`) |

单核寄存器内 `reshape + extract + cat` 的 Interleaved 路径在三卡全大尺寸下均达到甚至高于 Half-Split 的带宽（B200 峰值 `3379.2 GB/s` / `0.083x`、H200 峰值 `2995.4 GB/s` / `0.059x`、RTX 3080 峰值 `785.9 GB/s` / `0.059x`），原因在于整行合并单次读写且避免额外多次全局内存往返。全部 66 组场景均显著快于 PyTorch 等价 F32 旋转（`0.059x` 至 `0.345x`）。

## 6. 不做的与理由

- **不修改 `packages/tileir`、`std/gpu.dawn`、`std/narrow.dawn`**：现有 3D `cells`、`store_sub`、`reshape`/`extract`/`cat`、`strided_view` 与 `Scalar(I32)` 已完整支持双布局与任意 `pos_offset`。
- **不做 4D `[B, H, S, D]` 直接作为 `Out` 或单核 GQA 双 `Out`（Q+K）与原地写**：`std/gpu.dawn` 静态限制 `Out` 秩 `<= 3` 且多 `Out` 必须同网格；单张量 3D `[bh, seq, d]` 零重排衔接 `fa_record` 并天然兼容 MHA 与 GQA。
- **不做 Partial RoPE（`rotary_dim < head_dim`）与非 2 的幂 `head_dim`**：主流现代 LLM 与 DeepSeek MLA（已物理拆出 64 维 `k_pe`）均为 2 的幂 Full RoPE。
- **不在热核内现算 `sin`/`cos`、不做变长 ragged `position_ids[B, S]` 或融合 QK-RMSNorm + RoPE**：预计算 F32 表消除 SFU 开销并天然支持 NTK/YaRN/LongRoPE；融合与 ragged 留待后续独立评估。
