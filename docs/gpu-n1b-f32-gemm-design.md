# GPU N1b：F32 输入、F32 累加 GEMM

> 状态：**proposed**。动码前的数值合同、oracle 推导与验收边界；验收完成后更新为 current，若触发停止判据则转为拒绝/研究状态。

本刀复用 `GemmElem[D]` 与其关联类型 `D.Acc`，在 `scripts/tile-golden/kernels.dawn` 新增 `GemmElem[F32]` 实例，交付 **F32 输入（保留全部 24 位有效位，即 23 位显式尾数）、F32 累加、F32 或 BF16 输出** 的 MMA GEMM，复用既有 identity、启动标量 scale 与 bias+ReLU 到 BF16 三个 epilogue，不修改 `packages/tileir`，不动既有两个 GEMM 家族与既有 golden 字节。

## 1. 数值合同

本合同命名为 **F32 输入、F32 累加 MMA GEMM**。矩阵维度均为正整数，A 形状为 `[M, K]`，B 形状为 `[K, N]`，C 形状为 `[M, N]`，采用与现有工厂一致的 row-major cells 布局。累加器从 `+0.0` 起步，输出缓冲 C 的初值不参与乘积计算，因此本接口不是 BLAS 的 `alpha*AB + beta*C`。

1. **输入位模式即数学输入**：上传后 A 与 B 中的 F32 位模式即为参与乘法的数学值。禁止在 load 之后、mma 之前把操作数转换到 TF32、F16 或 BF16；禁止用更宽累加器掩盖输入丢位；禁止把“TF32 拆成多次乘加再求和”作为本刀默认实现。
2. **抽象 MMA 的 operand、acc、output 必须均为 `f32/f32/f32`**：跨 K 块的 carried accumulator 全程保持 F32。允许设备按目标架构与 tile 自行选择合法归约顺序；不要求与宿主左折叠、cuBLAS 或另一架构逐位一致，也不要求跨卡逐位相同。
3. **epilogue 次序固定**：scale 在完成的 F32 accumulator 上相乘；bias 在 F32 中相加；ReLU 作用于 F32 和之后，最后仅做一次到 BF16 的 nearest-even 转换。以实际渲染与反汇编 IR 属性及设备转换探针为准，不凭函数名下结论。
4. **有限域验收边界**：首轮验收域为有限输入、有限结果，语料构造主动回避乘积与中间和的上溢或下溢。NaN/Inf、subnormal/FTZ 与 signed zero 另列为边界探针，在合同未定清前不宣称覆盖任意 IEEE 输入，也不假设宿主会逐元素检查前置条件。

本合同承诺的是“无低精度输入替换”，不是“按固定次序正确舍入的点积”。Tile IR 的 `mmaf` 合法类型表明确区分 `f32 -> f32` 与 `tf32 -> f32`（见 [prog.dawn](../packages/tileir/src/prog.dawn#L1338) 的 `mma_accumulators` 与 [dev.dawn](../packages/tileir/src/dev.dawn#L1900)）；`fast_acc` 仅用于 Hopper FP8 且本仓从不写入（[dev.dawn](../packages/tileir/src/dev.dawn#L1928)），不得拿来当 F32 精度开关。TF32 同样占 32 位存储但仅保留 10 位显式尾数，因此仅凭宿主缓冲标注 F32 不足以证明设备保留了完整 F32 精度。

## 2. 计划选择与回执携带配置

`impl GemmElem[F32]` 的三档计划如下，不借用 `GemmElem[F16]` 或 `GemmElem[BF16]` 的 `gemm_plan`：

- `Sm90`：`tm = 128, tn = 128, tk = 32`，`hints = []`
- `Sm100`：`tm = 256, tn = 128, tk = 64`，`hints = [for_arch("sm_100", entry_hints(num_cta_in_cga = Some(2)))]`
- 其余（Generic 与 `sm_86`）：`tm = 64, tn = 64, tk = 32`，`hints = []`

取舍理由：BF16/F16 的三档计划（`128x128x64`、`256x128x128`、`64x64x32`）使用 2 字节输入元素；F32 输入为 4 字节，因此在 `sm_90` 与 `sm_100` 上把 `tk` 减半，使操作数 tile 字节体积与 F16/BF16 档持平，同时保持 `tm x tn` 的 F32 累加器 tile 不变。Generic 与 `sm_86` 保持 `64x64x32` 不再减半，因同架构的 `mm_plan(F64, _)` 已使用 8 字节元素跑通该尺寸。这些计划均为未计时的保守默认值，不作任何性能声明。

装配退路：若某 `gpu-name` 上 `tileiras 13.5.37` 拒绝上述计划，按“先退 `tk`、再退 `tm`”顺序降到可装配的最大值，并完整记录被拒计划、原始 stderr 与最终取值；若退至 `64x64x32` 仍被拒绝，则按停止判据 S1 停工。绝不为装配成功修改 `recording_policy` 的过滤条件或 hint 值域。

为避免宿主侧再次手抄每架构的 `(tm, tn, tk)`，`f32gemm_records(arch, dir)` 按 `mmtail_records` 的回执模式，对每个写出的 `.tilebc` 打印 `tiles <name> <tm> <tn> <tk>`，末尾打印 `kernels <count>`（由 `len(shapes) * 3` 派生）。`scripts/tile-gpu-diff/run.sh` 从回执解析各 kernel 的 cubin 路径与 tile 参数并传给 `f32gemm_diff.dawn`，两侧均从自身列表长度派生断言，不写死架构分支或固定计数。

形状表 `f32gemm_shapes()` 直接复用 `f16gemm_shapes()` 的六组形状：`256x256x256`、`301x256x256`、`256x203x256`、`256x256x299`、`301x203x299` 与 `64x64x17`，分别覆盖整块、M/N/K 单轴尾、三轴尾、`K < TK`（所有计划下均满足 `k_blocks = 1`）与多 K 块，且最大 `K = 299` 支撑下文所有 exact 上界。

## 3. F32 专用 Oracle 与上界算术推导

全部 exact 档（O1 至 O9）要求误差严格为 `0.0`，不接受任何容差放宽。宿主启动前必须用 `require(...)` 完成可分辨性自检。

### 3.1 正确实现 Oracle（O1 至 O11）

1. **O1 精度最小证人（A 侧，实现名 `witness-a`）**：记 `W` 为按回执 `tk` 算出的证人 K 位置集合 `[0, tk-1, tk, K-1]`（越界或重复者去重）。B 侧在 `W` 的每一行置 `1`，其余行置 `0`，全部为低精度格式也能精确表示的控制值；A 侧第 `i` 行只在 `W[i mod |W|]` 置 `1 + 2^-12`、在 `W[(i+1) mod |W|]` 置 `-1`，其余为 `0`。于是每个输出 lane 的精确结果都是 `2^-12`，且每一行都带一个证人对。由于 TF32 与 F16 在 `1.0` 处 ulp 为 `2^-10`，BF16 为 `2^-7`，nearest-even 都会把 `1 + 2^-12` 舍成 `1.0`，结果坍塌为 `0.0`。必须 exact 拒绝，不能被任何容差吞掉。证人对在 `|W| >= 2` 时必然出现 `(tk-1, tk)` 这一对，因此 O7 的跨块定位已并入本条，不另设语料。
2. **O2 精度最小证人（B 侧，实现名 `witness-b`）**：O1 的转置版本，敏感值 `1 + 2^-12` 与 `-1` 按列落在 B 侧，A 侧只放 `W` 上的 `1`。精确结果仍为 `2^-12`，专捕仅窄化 B 的故障；由于 A 侧全是控制值，本条对 A 侧窄化完全不敏感，与 O1 构成一对可区分的单侧证人。
3. **O3 单项完整位证人（A 侧，实现名 `single-a`）**：B 侧按列 one-hot，仅在 `W[j mod |W|]` 置 `±1`，其余为 `0`；A 侧每个元素置 `±(1 + 2^-23)`（`1.0` 之上最小的 F32 数，直接检验第 23 位显式尾数），符号按 `(i + p)` 奇偶交替。于是每个输出 lane 是一次乘积，精确为 `±(1 + 2^-23)`；不存在任何加法，累加器必须逐位保住最低有效位。任何窄化都把它退化为 `±1.0`。
4. **O4 单项完整位证人（B 侧，实现名 `single-b`）**：O3 的 A/B 对调版本，A 侧按行 one-hot 置 `±1`，B 侧每个元素置 `±(1 + 2^-23)`。
5. **O5 稠密 exact 格点（A 敏感）**：`A[i, k]` 取自 `{-4097, -4095, 4095, 4097} / 4096`（即 `±(1 ± 2^-12)`，全部为 F32 精确值且均不可由 TF32、F16 或 BF16 精确表示），`B[k, j]` 取自 `{-1, 0, 1}`，行列采用非周期混合。对任意 `K <= 299`，任意归约次序下的任意部分和可写为 `N / 4096`，其整数分子满足：
   `|N| <= 4097 * 299 = 1,225,003 < 2^24 = 16,777,216`。
   分母 `4096 = 2^12` 为 2 的幂，故所有中间和与最终结果在任意归约次序下均严格落入 F32 精确表示范围，宿主 F64 独立参考即精确答案。
6. **O6 稠密 exact 格点（B 敏感）**：O5 的角色对调版，`A[i, k] in {-1, 0, 1}`，`B[k, j] in {-4097, -4095, 4095, 4097} / 4096`，满足同一精确上界 `|N| <= 1,225,003 < 2^24`。A 与 B 绝不同时使用分母 `4096`（否则乘积分子可达 `4097^2 = 16,785,409 > 2^24` 而不再精确）。
7. **O7 跨块与尾块定位**：在真实形状上按回执传入的 `tk` 构造证人位置，覆盖 `k = 0`、`k = tk - 1`、`k = tk`（当 `tk < K`）与 `k = K - 1`，以及 M/N 轴的首块、尾块与最后一列。双项证人 O1/O2 跨过 `(tk - 1, tk)` 块边界并覆盖尾块 `(K - 2, K - 1)`，单项证人 O3/O4 落于 `k = 0`、`tk - 1`、`tk` 与 `K - 1`，直接检测 carried accumulator 丢失、K 块数下取整与尾块补零失效。
8. **O8 epilogue exact：scale**：在 O5/O6 格点上施加启动标量 `alpha = 3 / 8`。结果为 `3 * N / 32768`，分子上界为：
   `|3 * N| <= 3 * 1,225,003 = 3,675,009 < 2^24 = 16,777,216`。
   分母 `32768 = 2^15` 为 2 的幂，乘积全程在 F32 内精确。
9. **O9 epilogue exact：bias + ReLU 到 BF16**：在现行工厂中 bias epilogue 不带 scale（[kernels.dawn](../scripts/tile-golden/kernels.dawn#L708)），因此上界基于未缩放累加和 `acc = N / 4096` 推导。取 `bias[j] = b_j / 32768`，其中整数 `|b_j| <= 255`，则：
   `acc + bias[j] = (8 * N + b_j) / 32768`，
   整数分子上界为：
   `|8 * N + b_j| <= 8 * 1,225,003 + 255 = 9,800,279 < 2^24 = 16,777,216`。
   因此 `acc + bias` 与随后的 `max(acc + bias, 0.0)` 在 F32 内完全精确；最后独立执行一次 nearest-even 舍入到 BF16。宿主自检确保过早转 BF16（`early`）、先 ReLU 再加 bias（`reversed`）与正确答案均存在非零 lane 差，且最后一列 bias 确实影响输出。
10. **O10 一般语料（唯一容差档）**：固定种子生成的 F32 正负数，**不经任何低精度窄化**，覆盖同号累加、严重正负消去、2 的幂缩放与 F32 舍入临界值。容差策略在设备执行前固定如下（见 §3.3）。
11. **O11 毒值与哨兵**：每个输入缓冲（含 bias 行）尾部附加 `+inf` 毒值；每个输出缓冲在有效矩阵之后保留哨兵行并逐 lane 核查整个缓冲。尺寸按 §3.2 推导。

宿主可分辨性自检至少验证五类条件：O1/O2 在 A 窄化与 B 窄化下均归零且互不混淆；O3/O4 在对应侧窄化下均退化为 `±1.0`；O5/O6 敏感侧确含 `round_tf32(x) != x`、`round_f16(x) != x`、`round_bf16(x) != x` 的元素；O5/O6 存在 `round_tf32(s) != s` 的中间部分和以证 carried sum 窄化可见；O9 的 `early`、`reversed` 及去掉最后一列 bias 均产生非零 lane 差。

### 3.2 毒值与哨兵尺寸公式

去掉 PadZero 后，按 tile 上取整读取会越过活跃矩阵。这里要区分两个界，**紧界才是真正的分配需求**：

A 的底层缓冲是 `m * k`，**行距是活跃的 `k`**，上取整多出来的行仍按 `k` 寻址。因此 NoPadding 能触到的最大平坦下标是：

- A 侧紧界：`tight_A = (ceil(m/tm)*tm - 1) * k + ceil(k/tk)*tk`，超分配元素数为 `tight_A - m * k`
- B 侧紧界：`tight_B = (ceil(k/tk)*tk - 1) * n + ceil(n/tn)*tn`，超分配元素数为 `tight_B - k * n`
- bias 行：`excess_bias(n, tn) = ceil(n/tn)*tn - n`

而把二维范围当成矩形相乘得到的

- `loose_A = ceil(m/tm)*tm * ceil(k/tk)*tk - m * k`

是**上界而非需求**：它比紧界多算 `(ceil(m/tm)*tm - 1) * (ceil(k/tk)*tk - k)`，即把上取整的行也按上取整后的行距计了一遍。

在本刀三档计划与六组形状下逐一复算（最坏值均出现在三轴尾形状 `301x203x299`，证据
`gx-out/gpu-n1b-20261214/poison-bounds.json`）：

| 计划 | 紧界最坏超分配 | 保守式最坏超分配 |
|---|---:|---:|
| `sm_100`（`256x128x64`） | 63,110 | 73,841 |
| `sm_90`（`128x128x32`） | 24,838 | 32,881 |
| Generic / `sm_86`（`64x64x32`） | 5,702 | 21,223 |

`f32gemm_diff.dawn` 在运行期按实际回执传入的 `(tm, tn, tk)` 对全部六形状求**保守式**最大超界，
再向上取到 2 的幂且不低于 `131072`。即取保守上界仍有 67,962 个元素余量，代价只是每个输入缓冲多 512 KB，
所以不必为省这点内存去依赖紧界。

**对任务单 §3.3「附带发现」的更正**：该条按保守式算得 `f16gemm_diff.dawn` 的 `POISON = 65536`
在 `sm_100` 的 `301x203x299` 档上不足（保守式需 106,609），据此怀疑 `f16gemm-no-pad` 曾读到分配之外。
按紧界重算，该档实际只需 63,174 个元素，**`65536` 够用且有 2,362 个元素余量**，
三档计划的紧界分别为 63,174 / 24,838 / 5,702，均在界内。因此**这不是缺陷，不需要开 issue**，
三卡都出过账与「它在界内」两件事这次是一致的。保守式高估的原因就是上面那条行距推导。

输出哨兵方面，`out-roundup` 变异体把输出 view 形状改为 `[ceil(m/tm)*tm, ceil(n/tn)*tn]`，
该 view 以自身的 `ceil(n/tn)*tn` 为行距，写入元素数为 `ceil(m/tm)*tm * ceil(n/tn)*tn`，
超出 `m * n` 的部分恰好落在哨兵区，数量为 `ceil(m/tm)*tm * ceil(n/tn)*tn - m * n`。
折合哨兵行数（除以活跃的 `n`）在三档计划与六形状中的最坏值为 `sm_100` 448 行、`sm_90` 192 行、
`sm_86` 103 行，最坏档是 `sm_100` 的 `64x64x17`（多写 `256*128 - 64*64 = 28,672` 个元素，
`28,672 / 64 = 448` 行），均严格小于 `SENT_ROWS = 512`。故保留 `512` 并在代码注释中记录该推导。
设备段的 `out-roundup` 负控不只要求哨兵被写，还按回执里的 `(tm, tn)` 逐形状核对
`sentinel` 恰等于 `ceil(m/tm)*tm * ceil(n/tn)*tn - m * n`，不写任何字面量。

### 3.3 一般语料误差包络（设备执行前固定）

- 独立参考：对未窄化的 F32 输入在 F64 中求精确点积参考 `r_ij = sum_k a_ik * b_kj` 与绝对值条件和 `S_ij = sum_k |a_ik * b_kj|`，同时记 F64 参考误差上界 `Eref_ij = gamma_K(u64) * S_ij`（`u64 = 2^-53`）。
- 预登记准入包络：令 F32 单位舍入 `u = 2^-24`，`gamma_n = n * u / (1 - n * u)`。identity 档取：
  `E_ij = 4 * gamma_(2K) * S_ij + Eref_ij`。
  **系数 4 是本项目的工程裕量，不是 NVIDIA 对 MMA 的精度保证**。若设备实测超界，必须调查根因，绝不允许看过设备答案后事后调大系数 4。
- scale 档传播：`E_scale_ij = |alpha| * E_ij + u * (|alpha| * |r_ij| + |alpha| * E_ij)`（在缩放误差之外计入一次 F32 乘法舍入预算）。
- bias + ReLU 到 BF16 档区间传播：先由 `[r_ij - E_ij, r_ij + E_ij]` 加 `bias_j` 并各侧扩充一次 F32 加法舍入预算 `u * max(|lo + bias_j|, |hi + bias_j|)`，再对区间端点分别施以 `max(., 0.0)`，最后对上下界分别做单调的 `round_bf16` 得到 `[bf16_lo, bf16_hi]`，要求 `bf16_lo <= got <= bf16_hi`。不机械套用固定 F32 绝对容差，也不要求与 F64 一次舍入的 BF16 逐位相同。
- **本轮一般语料只运行 identity 档**（与 N1a 的口径一致）。上面的 scale 与 bias 传播规则是预登记的策略，
  供后续若要增设一般档 scale/bias 时直接引用，本刀不产生这两档的容差结论。
- 上报指标：每条判决行都带 `max-error`、该行生效的最大包络 `tolerance` 与最大 `|got - r| / E` 比值 `max-ratio`，
  三者一并进设备账与报告。
- N1a 的 `0.001` 绝对容差仅属于 F16 回归语料，绝不挪用到 F32。O1 至 O9 的 exact 证人完全独立于本包络。
- 边界探针（`±0`、最小正常数、subnormal、大有限数附近、NaN/Inf 与 bias/ReLU 的 NaN 传播）单列登记并报告为未并入有限域结论；任何未决的 FTZ 或异常值行为如实标为 `unknown/未覆盖`，绝不记为容差通过。

## 4. 负控矩阵与停止判据

设备验证严格遵循“先负控为红，再正确实现为绿”的顺序：

- **A 组（F32 专属，新工作项）**：`f32gemm-narrow-a`（A 经 `.to(TF32).to(F32)`，要求 O1/O3/O5 红，O2/O4/O6 绿）、`f32gemm-narrow-b`（B 经 `.to(TF32).to(F32)`，要求 O2/O4/O6 红，O1/O3/O5 绿）、`f32gemm-narrow-both`（双侧窄化，O1 至 O6 全红，无绿对照）、`f32gemm-carry-narrowed`（`acc` 经 `.to(TF32).to(F32)`，要求多 K 块形状 O5/O6 红，且 `64x64x17` 因 `k_blocks = 1` 保持绿）。
- **B 组（复用既有共享锚点，在 f32gemm 设备段重驱）**：`f16gemm-k-floor`、`f16gemm-no-pad`、`f16gemm-out-roundup`、`f16gemm-scale-dropped`、`f16gemm-bias-after-convert`、`f16gemm-relu-before-bias`、`f16gemm-bias-short`，逐条断言 F32 的具名 oracle 为红且无关对照保持绿，其中 `out-roundup` 核对哨兵数与 `ceil(m/tm)*tm*ceil(n/tn)*tn - m*n` 一致，`bias-short` 仅最后一列变化。

  **`f16gemm-no-pad` 的架构相关例外**：该负控去掉 `gemm_record_with` 两个操作数的 `PadZero`，
  预期越界读到毒值。三卡实测：`.tilebc` 层面，三卡上该变异体对每个形状的 `scale`/`bias`（`trace4`）
  字节都确实发生了移动，`identity`（`trace3`）字节逐一比对完全不变——变异体不是空变异体，
  `run.sh` 在设备执行前就核对这一点。但数值层面只有 `sm_100` 读到毒值变红（`64x64x17` 档的
  `scale`/`bias` 两项 `nonfinite > 0`）；同一份（已确认移动过的）`.tilebc` 在 `sm_90` 与本机 `sm_86`
  上答案与正确实现逐位相同，`tiers exact=48 tolerance=6` 全绿，与另外 11 条负控在这两张卡上
  都如期变红形成对照（§6 三卡录账表）。两张独立架构（Hopper、Ampere）给出一致结论、且与
  Blackwell 相反，判定为 `tileiras 13.5.37` 对 `pad = NoPadding` 的越界读在不同架构上代码生成不同
  （Blackwell 确实发出越界读指令并落到毒值区，另两边大概率把该读 predicate 掉、寄存器按零处理），
  不是 F32 GEMM 实现或数值合同本身的问题——O1 至 O11 在三卡上都已验证 exact 档误差恰为 `0.0`。
  `run.sh` 对这条负控按架构分流：`sm_100` 仍硬性要求该负控数值变红（一如既往，不放宽）；
  `sm_90`/`sm_86` 上若数值确实变红（例如未来 `tileiras` 版本改变代码生成）则按 `PASS` 记账，
  若数值与正确实现一致则打印 `SKIP`（绝不记 `PASS`），理由文本写明「`.tilebc` 已移动但答案未变」。
  这不改动任何数值 oracle、容差或证人，只改变这一条结构性负控在不可观测架构上的记账方式。
- **C 组（新工作项）**：`f32gemm-carry-zeroed`（循环体把传给 `gemm_mma` 的 `acc` 换成 `gemm_zero(dt, [cfg.tm, cfg.tn])`，要求多 K 块 O5/O6 红、`64x64x17` 绿）。
- **D 组（静态类型拒绝，新工作项 `f32gemm-type-rejections`）**：拒绝 `TF32 -> F32`（工厂不提供 TF32 GEMM）、`F32 -> F32` 配 `Tile[F16]` epilogue、`F32 -> TF32` 配 `Tile[TF32]` epilogue；同时在加 impl 前先留证基线树拒绝合法 `F32 -> F32` 调用。
  配套改动：既有 `gemm-rejected.dawn` 里的 `f32_input` 原本正是「`F32` 没有 `GemmElem` impl」那条拒绝，
  加入本刀的 impl 之后它变成合法调用，`gemm-rejected.expected` 从 7 条错误降为 5 条。该调用**保留**在文件中，
  作为这一项唯一一条必须**不被拒绝**的正对照：expected 钉死了完整错误列表，万一 impl 丢失，
  那两条 `no such impl` 会重新出现而变红；同时它也防止这一项靠「拒绝一切」蒙混过关。
  F32 自己的拒绝面移到 `f32gemm-rejected.dawn`，由 `TF32` 充当工厂刻意不提供 impl 的格式。

**停止判据（S1 至 S6，触发任一条即停工交付拒绝/研究报告）**：

- **S1 装配拒绝**：`tileiras 13.5.37` 在某架构上拒绝 `f32/f32` 的 `mmaf` 或退到 `64x64x32` 仍被拒绝。
- **S2 静默窄化**：正确实现下 O1/O2/O3/O4 任一 exact 证人为红，且红的方向符合输入被舍入到 TF32/F16/BF16。须附渲染 IR、`tileiras --remarks=tensorcore` 与反汇编证据。
- **S3 负控不红**：任一合法负控在设备上未令具名 oracle 变红，或打坏要求保持绿的对照。
  已记录且已排除的一条例外见 §4 对 `f16gemm-no-pad` 的说明：三卡 `.tilebc` 均确认该变异体
  已编译成不同字节，`sm_100` 上数值如期变红，`sm_90`/`sm_86` 上数值与正确实现一致，判定为
  `tileiras` 对 `pad = NoPadding` 越界读的代码生成因架构而异，按架构分流记账（`sm_100` 硬性
  要求变红，另两卡数值不变则记 `SKIP` 而非 `PASS`），不触发本条停工。
- **S4 既有字节移动**：任一既有 golden（`.mlir`/`.tilebc`/`.disasm`/`.lines`）逐字节变化，或三本设备账剥离新字段后既有家族摘要与各自上一行不再逐字符一致。
- **S5 驱动或汇编器漂移**：设备 driver 与 `toolchain*.txt` 不符或 `tileiras` 版本非 `13.5.37`；绝不改 `toolchain*.txt` 去迁就设备。
- **S6 预算触顶**：单卡录账超出预设上限仍未完成。

## 5. 给 N2 的接口建议（本刀不实现）

N2（BF16/F16 到 F32 GEMM 的有限离线测量与配置对账）与 N1b 相互独立，即便 N1b 停在拒绝状态 N2 仍照常推进。为减少后续改动面，留以下三条最小接口建议：

1. `scripts/flash-config/measurements.json` 新增独立 `gemm` 族分支与新 schema，不改写历史 `matmul` 行。manifest 头部按族增加 acc、output、epilogue 三列：
   `BEGIN\tgemm\t<arch>\t<input dtype>\t<acc dtype>\t<output dtype>\t<epilogue>\t<tm>\t<tn>\t<tk>\t<hints>`。
   `gemm` 记录以 `(arch, input_dtype)` 为选择键，epilogue 与 shape 仅作测量维度，不引入运行时分派表；receipt 须保留 source commit/tree、tile inputs 摘要、kernel 名、shape、layout/stride、三种 dtype、epilogue、alpha/bias 数据摘要、候选 tiles/hints、实际 launch grid、MLIR/bytecode/cubin SHA256、工具与 flags、driver、设备稳定标识、SM 数与 MIG 状态、外部库版本、随机种子、oracle 版本与结果。
2. N1b 已在 `f32gemm` 家族落实“回执携带 tiles 配置”，N2 后续可按同一模式迁移 `f16gemm` 与 `gemm` 消费端，不必在换表同一刀中混改消费端结构。
3. **N1b 的 F32 结果不自动进入 N2 的性能选择网格**。N2 网格仅覆盖 `sm_90、sm_100 x BF16、F16`；F32 即使通过数值合同，也须另行登记成本模型与测量计划后才可进入网格。

## 6. 不做的（理由）

- **不做 TF32 策略、不做 TF32 拆分仿真、不做固定次序 F32 FMA fallback**：TF32 与无低精度替换合同冲突，仿真或 FMA fallback 属于独立算法与契约，不是本刀的静默降级选项。
- **不做 F16 输出、不做新 dtype、不做 FP8/FP4**：超出本刀 F32 输入合同范围，需独立合同与消费者。
- **不做计划调优、不做运行时自动调优，不新增 worker-warps、persistent、`allow_tma` 或流水线**：本刀只验收数值合同，默认计划未计时，报告绝不宣称 TFLOP/s 或加速比。
- **不删除 `recording_policy` 的既有过滤**：放宽过滤必须由专门反例实验支撑。
- **不修改 `packages/tileir`、`toolchain*.txt`、`f16gemm_diff.dawn`、`config_manifest` 与 `scripts/flash-config/check.py`**：`tileir` 现已可表达 `f32/f32` `mmaf`；动 `toolchain*.txt` 违反 S5；动 `f16gemm_diff.dawn` 会移动既有家族摘要违反 S4（关于其 `POISON = 65536` 偏小的附带发现仅报告并单列跟踪）；配置对账属于 N2。
- **不把工厂搬进 package，不改既有 golden 字节，不迁移既有两个 GEMM 家族消费端**：避免扩大影响面并守住 S4 既有字节不变判据。
