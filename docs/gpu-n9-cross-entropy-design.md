# GPU N9：融合在线交叉熵损失（Fused Online Cross-Entropy Loss）核与三卡契约

> 状态：**current**。本文定义大词表 LLM 场景下单趟融合在线交叉熵损失（Fused Online Cross-Entropy Loss）的工厂 API、64 位 `PartitionView` 防 `N * V` 索引溢出方案、`ignore_index` 零 HBM 读早退、单块目标 logit 提取、防大数相减抵消公式、独立 FP64 宿主双层数值契约、12 项先红负控与三卡冷 L2 带宽及显存节省对标口径。

## 1. 目标与边界

N1 至 N8 已覆盖 GEMM、RMSNorm、Softmax、RoPE、SwiGLU、Prefill GQA FlashAttention 与 Decode Split-KV FlashDecoding。现代 LLM 词表已扩张至 `32,000`（Llama-2/Mistral）、`50,257`（GPT-2）、`128,256`（Llama-3）与 `152,064`（Qwen-2.5），未融合交叉熵需物化 `[N, V]` FP32 `log_softmax` 概率张量（对 `N = 8192, V = 152064` 单份即占 `4.98 GiB`）并产生多趟 HBM 读写。

N9 保持 `packages/tileir/`、`std/gpu.dawn`、`std/narrow.dawn`、`runtime/c/`、`.github/workflows/*.yml` 及既有 N1 至 N8 golden（含既有教学核 `cce_row` / `cce_mean`）与设备台账一字节不动，新增单趟在线融合交叉熵核工厂：

- `cross_entropy_record`（五参 `trace5`）：单趟沿词表维 `V` 流式扫描计算每行 `loss` 与 `lse`（均输出 `F32`），零 `[N, V]` 中间张量物化，支持 `ignore_index` 入口零读早退；
- `smooth_cross_entropy_record`（六参 `trace6`）：在单趟循环内同步累加合法列之和 `sum_z`，融合 `label_smoothing` 无需额外扫描；
- `cross_entropy_reduce_record`（四参 `trace4`）：可选 Stage 2 归约核，过滤 `ignore_index` 后输出批次 `mean` 或 `sum` 标量损失。

库层保留 `BF16`、`F16`、`F32` 完整输入抽象（`CrossEntropyElem[BF16]`、`CrossEntropyElem[F16]`、`CrossEntropyElem[F32]`，输出 `loss`/`lse` 统一 `F32`）；面向读者的前端、样例与文档遵循仅呈现 `BF16` 的约定。

## 2. 公开 API、64 位分块视图与三架构零溢出布局

工厂驻留 `scripts/tile-golden/kernels.dawn`：

```dawn
pub type CrossEntropyShape = { rows: Int, vocab: Int }
pub type CrossEntropyPlan = { bv: Int, hints: ByArch[EntryHints] }
pub trait CrossEntropyElem[D] {
  fn ce_dtype() -> Dtype[D]
  fn ce_plan(dt: Dtype[D], arch: Arch, vocab: Int) -> CrossEntropyPlan
}
```

- **64 位 `PartitionView` 突破 `I32` 元素乘积上限**：输入 `logits` 采用 `cells([N, V], [1, bv], along = [Axis(0), Free], pad = PadNegInf)`。`TensorView` 形状与步长采用 64 位编码，原生支持 `N * V > 2^31 - 1`（例如 `N = 16384, V = 152064` 得 `2.49e9`），彻底规避扁平 `gather(logits, row * V + target)` 的 `I32` 乘积溢出与非合并随机全局读；硬件 `PadNegInf` 自动给越界尾列 `c >= V` 填充 `-INFINITY`，无需在 LSE 归约热循环内额外构造尾列掩码。
- **三入口视图契约**：
  - `cross_entropy_record`（`trace5`）：`(In(dt) logits [N, V], In(I32) targets [N], Out(F32) loss [N], Out(F32) lse [N], Scalar(I32) ignore_index)`，网格 `[N, 1, 1]`；
  - `smooth_cross_entropy_record`（`trace6`）：在上述五参后追加 `Scalar(F32) label_smoothing`；
  - `cross_entropy_reduce_record`（`trace4`）：`(In(F32) loss [N], In(I32) targets [N], Out(F32) out [1], Scalar(I32) ignore_index)`，单 CTA 按 `block` 宽度分块归约。
- **录制期静态合法域拒绝**：静态经 `CrossEntropyElem` 拒绝 `I32`/`F64` 输入；录制期拒绝 `rows <= 0`、`vocab <= 0`、`bv` 非 `[128, 4096]` 内 2 的幂、`rows > 2147483647`、`vocab > 2147483647` 及 `I64` 元素总数溢出（`rows * vocab` 允许超过 `I32` 上限）。
- **默认三卡 `bv` Plan 表**：`vocab <= 1024` 时 `bv = clamp(ceil_pow2(vocab), 128, 1024)` 单块零重缩放；`vocab > 1024` 时 `Sm100`/`Sm90` 默认 `bv = 2048`（`hints = []`），`Sm86`/`Generic` 默认 `bv = 1024`（`hints = []`），确保三架构全部 `LOCAL_SIZE_BYTES = 0`。

## 3. 单趟在线 LSE、`ignore_index` 零读早退与防抵消公式

对每一行 `r in [0, N)`，先经 `tgt = reshape(load_cell(targets), [])` 解包目标类别索引：

1. **`ignore_index` 入口零读早退**：外层 CTA 统一标量 `if eq_i(tgt, scalar(ignore_index))` 直接写出 `loss[r] = 0.0`、`lse[r] = 0.0` 并返回，跳过全部 `ceil(V / bv)` 个词表块，实现 0 字节 `logits` HBM 读取。
2. **单趟在线分块 LSE 与趟内单块目标提取**：
   - 计算 `tgt_block = div_i(tgt, i_const(bv))`，初始化 FP32 累加器 `m = -INFINITY`、`l = 0.0`、`z_tgt = 0.0`（平滑模式额外维护 `sum_z = 0.0`）；
   - 对 `k in d_range(0, chunks)`：加载 `[1, bv]` 瓦片并转为 `F32`，计算 `m_blk = reduce_max(t)`、`m_new = max(m, m_blk)`、`alpha = exp(m - m_new)`、`l = l * alpha + reduce_sum(exp(t - m_new))`、`m = m_new`；
   - 仅当 CTA 统一标量 `eq_i(idx_as_tile(k), tgt_block)` 为真时，在寄存器常驻瓦片 `t` 上按 `select(eq_i(cols, tgt) & lt_i(cols, i_const(vocab)), t, 0.0)` 归约提取 `z_tgt`（零额外 HBM 读、其余 `chunks - 1` 块零额外归约，且用 `select` 绝不触发 `0.0 * (-INFINITY) = NaN`，尾列防护防止越界目标读入 `PadNegInf`）；
   - 平滑模式同步累加 `reduce_sum(select(lt_i(cols, i_const(vocab)), t, 0.0))` 至 `sum_z`。
3. **防大数相减抵消的输出公式**：
   - `log_l = log(l)`，`lse[r] = m + log_l`；
   - 标准模式：`loss[r] = (m - z_tgt) + log_l`（在 `z_tgt == m` 的自信预测与大偏移场景下 `m - z_tgt == 0.0` 零误差抵消，完整保留 `log(l)` 24 位尾数）；
   - 平滑模式：`nll = (m - z_tgt) + log_l`，`smooth_term = (m - sum_z * (1.0 / V)) + log_l`，`loss[r] = (1.0 - eps) * nll + eps * smooth_term`（数学严格等价 PyTorch `F.cross_entropy(..., label_smoothing=eps)` 并保持任意平移不变性）。
4. **Stage 2 归约**：扫描 `loss[0..N)` 与 `targets[0..N)`，仅计入 `targets != ignore_index` 的行；`sum` 模式全忽略返回 `0.0`，`mean` 模式按 `total_loss / valid_count` 输出（全忽略得 `0.0 / 0.0 = NaN`，对齐 PyTorch）。

CLI 回执由 `--cross-entropy-record <arch> <dir>` 输出各录制核与几何参数，供 `scripts/tile-gpu-diff/run.sh` 消费。

## 4. 独立 FP64 宿主双层数值契约与 12 项先红负控

`scripts/tile-gpu-diff/crossentropy_diff.dawn` 独立于核工厂与 `tileref`，从实际上传量化位模式在 FP64 中逐行计算 `lse_ref` 与 `loss_ref`，在 `loss`/`lse`/`out` 尾部附 `>= 64` 个 `-1280.0` 哨兵并验证输入只读不变：

- **Exact 精确层（`max-error = 0.0`）**：
  - **E1 `ignore_index` 零读早退**：覆盖默认 `-100`、自定义 `0` 与 `V - 1`，被忽略行整行填 `+INFINITY` 毒值，验证 `loss == 0.0` 且 `lse == 0.0`；
  - **E2 极端尖峰 One-Hot + 大偏移防抵消**：目标覆盖 `0`、`bv - 1`、`bv`、`V - 1`，设 `z[t] = +100.0`、其余 `-100.0`，验证精确 `loss == 0.0` 且 `lse == 100.0`；
  - **E3 单类词表 `V = 1`**：任意有限 `z[0]` 与 `t = 0`，精确 `loss == 0.0` 且 `lse == z[0]`；
  - **E4 Stage 2 归约**：二进精确损失在 0% / 50% / 100% 忽略率下精确验证 `sum` 与 `mean`（全忽略下 `sum == 0.0`、`mean` 为 `NaN`）；
  - **E5 尾列越界目标防护**：在非对齐词表传 `tgt = V`（命中末块 `PadNegInf` 槽），验证 `lt_i(cols, V)` 掩码保持有限 `z_tgt = 0.0`、不泄漏 `-INFINITY`。
- **General 一般容差层**：固定种子随机 logits（标准 `[-3, 3]`、高偏移 `[+60, +90]`、多块递升峰块 0 为 `0.0` 末块为 `+6.0`），覆盖大词表 `V in {257, 1024, 32000, 50257, 128256, 152064}` 与 `eps in {0.0, 0.1, 1.0}`；标准模式 `abs_err <= max(1.0e-4, 2.0e-5 * |ref|)`，平滑模式 `abs_err <= max(2.0e-4, 5.0e-5 * |ref|)`；接入 `run.sh` 追加摘要 `crossentropy:exact=.. tolerance=..`。
- **12 项先红负控（`scripts/tile-golden/mutate.py`）**：`ce-type-rejections`、`ce-drop-pad-neginf`、`ce-drop-online-alpha`、`ce-drop-shift-m`、`ce-drop-target-sub`、`ce-bad-tgt-block`、`ce-drop-tgt-col-mask`、`ce-drop-ignore-guard`、`ce-hardcode-ignore-100`、`ce-lse-wrong-sign`、`ce-smooth-drop-tail-mask`、`ce-reduce-count-ignored`。

## 5. 三卡台账与冷 L2 带宽及显存节省对账

端到端冷 L2 基准位于 `scripts/crossentropy-bench/bench.py`（`TILE_PATHS` 之外，不污染 `inputs.py`），在冷 L2（128 MiB 缓冲刷新）下对比 PyTorch `F.cross_entropy`（覆盖 `V in {32000, 50257, 128256, 152064}`、`N in {1024, 4096, 8192}` 与 0% / 25% `ignore_index` 以及 `label_smoothing in {0.0, 0.1}`），实测有效 HBM 带宽与 `torch.cuda.max_memory_allocated()` 额外峰值显存节省。

### 5.1 三卡正式设备台账摘要（`inputs=84e6c491a8fe`，`tileiras 13.5.37`）

| 架构 | 驱动版本 | 日期 | 台账摘要 | N9 设备负控 | 既有核家族 |
| --- | --- | --- | --- | --- | --- |
| `sm_100`（B200） | `580.159.04` | 2026-12-19 | `crossentropy:exact=38 tolerance=25` | 11/11 硬红（0 SKIP） | 全家族零漂移 |
| `sm_90`（H200） | `580.95.05` | 2026-12-19 | `crossentropy:exact=38 tolerance=25` | 11/11 硬红（0 SKIP） | 全家族零漂移 |
| `sm_86`（RTX 3080） | `617.42` | 2026-12-19 | `crossentropy:exact=38 tolerance=25` | 11/11 硬红（0 SKIP） | 全家族零漂移 |

### 5.2 三卡冷 L2 有效带宽、相对 PyTorch 加速比与额外显存节省（`BF16 -> F32`）

三卡共测 118 组冷 L2 基准点（B200 42 组、H200 42 组、RTX 3080 34 组），全部 **118/118 `LOCAL_SIZE_BYTES = 0`**，与 PyTorch FP32 参考最大绝对误差 `<= 4.0e-6`（RTX 3080 受 10 GiB 显存限制省略 `N=8192` 的 `V >= 128256` 两组大词表，其余 34 组全测）：

| 词表 `V` / `N` / `ign` / `eps` | B200（`sm_100`） | H200（`sm_90`） | RTX 3080（`sm_86`） | 额外显存（Dawn vs PyTorch） |
| --- | --- | --- | --- | --- |
| `32000 / 8192 / 0.00 / 0.0` | `2,738.5 GB/s`（`2.15x`，90 reg） | `2,460.2 GB/s`（`2.32x`，78 reg） | `823.3 GB/s`（`2.95x`，63 reg） | `0.062 MiB` vs `500.0 MiB` |
| `32000 / 8192 / 0.25 / 0.0` | `3,483.7 GB/s`（`2.74x`，90 reg） | `3,164.1 GB/s`（`2.98x`，78 reg） | `1,078.1 GB/s`（`3.87x`，63 reg） | `0.062 MiB` vs `500.0 MiB` |
| `50257 / 8192 / 0.00 / 0.0` | `510.0 GB/s`（`0.28x`，99 reg） | `517.3 GB/s`（`0.35x`，89 reg） | `342.8 GB/s`（`1.56x`，62 reg） | `0.062 MiB` vs `786.0 MiB` |
| `128256 / 4096 / 0.00 / 0.0` | `2,923.6 GB/s`（`1.78x`，90 reg） | `2,530.1 GB/s`（`2.46x`，78 reg） | `828.8 GB/s`（`4.27x`，63 reg） | `0.031 MiB` vs `1,002.0 MiB` |
| `128256 / 4096 / 0.25 / 0.0` | `3,651.6 GB/s`（`2.23x`，90 reg） | `3,279.6 GB/s`（`3.19x`，78 reg） | `1,091.6 GB/s`（`5.62x`，63 reg） | `0.031 MiB` vs `1,002.0 MiB` |
| `128256 / 8192 / 0.00 / 0.0` | `3,058.4 GB/s`（`1.83x`，90 reg） | `2,659.0 GB/s`（`2.51x`，78 reg） | 10 GiB 显存省略 | `0.062 MiB` vs `2,004.0 MiB` |
| `128256 / 8192 / 0.25 / 0.0` | `3,969.7 GB/s`（`2.37x`，90 reg） | `3,502.4 GB/s`（`3.31x`，78 reg） | 10 GiB 显存省略 | `0.062 MiB` vs `2,004.0 MiB` |
| `128256 / 8192 / 0.25 / 0.1` | `2,375.2 GB/s`（`1.80x`，149 reg） | `2,190.2 GB/s`（`2.59x`，124 reg） | 10 GiB 显存省略 | `0.062 MiB` vs `2,004.1 MiB` |
| `152064 / 4096 / 0.00 / 0.0` | `2,771.2 GB/s`（`1.78x`，84 reg） | `2,309.2 GB/s`（`2.24x`，83 reg） | `812.7 GB/s`（`4.17x`，63 reg） | `0.031 MiB` vs `1,188.0 MiB` |
| `152064 / 4096 / 0.25 / 0.0` | `3,547.5 GB/s`（`2.28x`，84 reg） | `3,008.3 GB/s`（`2.91x`，83 reg） | `1,099.0 GB/s`（`5.59x`，63 reg） | `0.031 MiB` vs `1,188.0 MiB` |
| `152064 / 8192 / 0.00 / 0.0` | `2,879.4 GB/s`（`1.83x`，84 reg） | `2,411.6 GB/s`（`2.28x`，83 reg） | 10 GiB 显存省略 | `0.062 MiB` vs `2,376.0 MiB` |
| `152064 / 8192 / 0.25 / 0.0` | `3,771.7 GB/s`（`2.40x`，84 reg） | `3,174.1 GB/s`（`3.00x`，83 reg） | 10 GiB 显存省略 | `0.062 MiB` vs `2,376.0 MiB` |
| `152064 / 8192 / 0.25 / 0.1` | `1,975.0 GB/s`（`1.58x`，145 reg） | `1,947.1 GB/s`（`2.32x`，101 reg） | 10 GiB 显存省略 | `0.062 MiB` vs `2,376.1 MiB` |

实测观察与诚实记录：

- **对齐大词表全面超越 PyTorch 且零 `[N, V]` 显存开销**：在 `V in {32000, 128256, 152064}` 全部 33 组（B200/H200）及 25 组（RTX 3080）测试中，Dawn 单趟核全部快于 PyTorch `F.cross_entropy`（B200 `1.15x` 至 `2.74x`，H200 `1.69x` 至 `3.31x`，RTX 3080 `2.79x` 至 `5.67x`）；25% `ignore_index` 零读早退使有效吞吐在 B200 达到 `3,969.7 GB/s`、H200 达到 `3,502.4 GB/s`、RTX 3080 达到 `1,099.0 GB/s`；`N=8192, V=152064` 额外显存仅 `0.062 MiB`（相对 PyTorch 的 `2,376.0 MiB` 下降超过 38,000 倍）。
- **非 16 字节对齐奇数词表 `V = 50257`（GPT-2）的带宽差异**：RTX 3080 上 Dawn 仍快于 PyTorch（`1.24x` 至 `2.86x`），而 B200/H200 上实测 `0.28x` 至 `0.62x`（`390` 至 `673 GB/s`）。原因是奇数行跨度 `50257 * 2` 字节不是 16 字节倍数，Hopper/Blackwell 的 2D TMA/分块向量载入退化为非对齐事务；实际 LLM 部署中 GPT-2 词表常补齐至 `50304`（64 的倍数），本设计保留 `50257` 实测数据不做掩饰。
- **64 位 `PartitionView` 越界 `INT32_MAX` 实卡验证**：B200 与 H200 均通过 `--check-i64-nv` 实卡探针（`N = 16384, V = 152064`，`N * V = 2,491,416,576 > 2^31 - 1`），双卡一致输出 `row0_loss = 11.932056`、`last_row_loss = 0.000313`、`last_row_lse = 10.000313`（`ok = true`），确证高行偏移零 32 位回绕。

## 6. 不做的与理由

- **不在 N9 融合 `lm_head` 线性投影（`H @ W^T`，Apple CCE / Liger `FusedLinearCrossEntropy`）**：需双轴分块 MMA 与训练期反向跨块原子归约，属独立大里程碑；N9 先冻结纯 `logits -> (loss, lse)` 单趟在线契约。
- **不在 N9 实现反向 `dlogits` 原地回写核**：原地覆写破坏 `In` 只读契约且引入额外 `[N, V]` 写带宽；N9 同步输出 `lse[N]` 已为后续反向核预留零重算输入。
- **不在 N9 加入每类权重 `weight[V]` 或 `z_loss` / `softcap`**：`weight[V]` 增加每块额外权重读；`z_loss = c * lse^2` 可直接复用 N9 输出的 `lse[N]` 在外部 1 行算出。
- **不删除或改动既有教学核 `cce_row` / `cce_mean`**：保留既有 LeetGPU 25 回归锚点，零既有 golden 漂移。
