# GPU N3：residual + RMSNorm 数值 oracle 提案

> 状态：**historical**。本文的数值 oracle 提案已由 [GPU N3：RMSNorm 核与三卡数值及性能契约](gpu-n3-rmsnorm-design.md) 吸收并推进实施，保留原稿作为设计背景记录。

本提案把 N3 的舍入边界、独立参考和可失败的验收输入写全。
实施仍须等待 P4 放行，并遵循 N1b/N2 后推进 N3 的顺序。
本文没有性能测量，不承诺融合收益，也不将设计文档计作 N3 能力交付。

## 1. 现状、问题与继承范围

基线为 `14bfe2ec3a2f74abbc8d70a1164876c372050392`。
[kernels.dawn](../scripts/tile-golden/kernels.dawn) 的 `fused_rms_norm` 已经融合
residual add 与 RMSNorm：固定 64 行、256 列，输入、权重、运算和输出均为 F64，
epsilon 为 `1.0e-5`；先相加，再平方和、除 `FR_D`、sqrt、除法、乘权重。
[matrix.txt](../scripts/tile-golden/matrix.txt) 已登记该 kernel。
因此 N3 要补的是窄格式合同及独立 oracle，不能称为首次新增融合。

同文件的 `rms_norm` 没有权重或 residual，`llama_rms` 有权重但没有 residual，
且使用 rsqrt；三者都不能直接充当新合同的数值答案。
[N1a 设计](gpu-n1a-f16-gemm-design.md) 可借鉴上传位模式、exact/一般语料分层、
合法数值变异和整缓冲哨兵的方法；其 GEMM 的 `0.001` 容差不适用于 N3。
本提案承接 N1b/N2 研究的“先定合同、再定探针、最后实施”方法，
把独立数学参考、实际 IR 和真实上传/launch/读回分别验收。

RMSNorm 按均方根缩放，不减均值；原论文提出放弃重居中。
本提案采用带 epsilon 与逐列 gamma 的定义，epsilon 放在平方根内。
依据：[原论文](https://arxiv.org/abs/1910.07467)、
[PyTorch RMSNorm 定义](https://docs.pytorch.org/docs/2.15/generated/torch.nn.RMSNorm.html)。
这些来源确定公式含义；下面的 residual 顺序、类型和舍入策略是本项目的建议。

## 2. 推荐合同与尚未裁决项

对行 `r`、有效列 `0 <= j < N`，数学目标为：

```text
h[r,j] = decode(x[r,j]) + decode(residual[r,j])
m[r]   = sum(h[r,j]^2, j=0..N-1) / N
y[r,j] = gamma[j] * h[r,j] / sqrt(m[r] + epsilon)
```

上式只说明目标；实际逐步 F32 舍入以第 3 节为准。
建议首刀一行一 CTA，`1 <= N <= 257`、`R >= 1`，列连续的 row-major，
行 stride 显式描述，首轮只验紧凑的 N 与尾部测试用的 B 两种 stride；
gamma 为所有行共用的 `[N]` 向量，输出为独立 `[R,N]` 缓冲。
列 tile 宽度 `B` 是覆盖 N 的最小二次幂，最多 512；B 不参与数学分母。
这些是拟议范围上限，不是资源或性能实测结论。

| 档位 | x / residual 存储 | gamma 存储 | 相加 / 平方 / 归约 / 归一化 | 输出 | 提议状态 |
| --- | --- | --- | --- | --- | --- |
| 主验收 | BF16 / BF16 | F32 | F32 | F32 | 推荐首刀，便于观察舍入差异 |
| 对照 | F16 / F16 | F32 | F32 | F32 | 同合同独立验收，不借用 BF16 结果 |
| 输出转换 | 同一已验收主档或对照档 | F32 | F32 | 与输入相同的窄格式 | 推荐后续子项；仅最后转换一次 |
| 宽输入 | F32 / F32 | F32 | F32 | F32 | 待裁决，不纳入首刀承诺 |
| 混合/窄权重 | 混合 x/residual 或窄 gamma | 未定 | 未定 | 未定 | 待真实消费者与独立探针，不默认支持 |

BF16 有 7 个显式尾数位；F32 累加不会恢复上传时已经舍掉的位。
PyTorch 的 CPU BF16 实现说明也区分 BF16 存储、提升后的算术及 F32 reduction。
这只是选择更宽运算的参考，不是本项目 GPU 已兑现该合同的证据。
[BF16 格式与 F32 归约说明](https://pytorch.org/blog/empowering-pytorch-on-intel-xeon-scalable-processors-with-bfloat16/)。
F16 的 10 个显式尾数位依据 [NVIDIA binary16 定义](https://docs.nvidia.com/cuda/archive/13.5.0/cuda-math-api/cuda_math_api/struct____half.html)；
后文格点、midpoint 和不可表示的整数都由这些格式位数推导。

推荐 `RN32(decode(x) + decode(residual))`，两项先提升再相加。
候选 `decode(RN_D(decode(x) + decode(residual)))` 会在残差和上多一个窄格式舍入；
例如 BF16 的 `1 + 2^-8` 在 nearest-even 下变成 1，提升后 F32 相加则保留 `2^-8`。
两种合同可由第 5 节 A3 观察，不能用“都是 F32 accumulator”混同。
这里及下文 RN 表示 round-to-nearest, ties-to-even；格式事实见上述资料，例值为本文推导。

拟议验收域：有效输入和 gamma 有限；epsilon 是显式传入的有限正 F32 值，
不采用依输入 dtype 改变的默认 epsilon。除零探针外，非零中间量与输出均保持 normal，
且平方、归约、除法和 gamma 乘法不溢出。语料制备时证明这些条件，
不宣称已有宿主会逐元素检查。零行允许结果为零。
NaN/Inf、subnormal/FTZ 与负零位模式策略尚未裁决，不能纳入一般正确性声明。
输入输出别名、原地更新 residual 及额外返回残差和也不在首刀接口内。

## 3. 逐步舍入点与 IR 审计

参考必须从实际上传字节解码，不能从上传前的 sin/cos 或宿主原值计算。
对每个有效 lane，建议固定以下合同；epsilon 的 F32 位模式也必须归档。

| 步骤 | 拟议操作与舍入点 | 禁止静默替换 |
| --- | --- | --- |
| 载入 | 解码已量化的 D，分别精确提升到 F32；gamma 解码为 F32 | 重新生成未量化宿主输入，或先把 gamma 窄化 |
| 残差和 | `s = RN32(x32 + residual32)` | D 中相加、相加后转回 D、漏 residual |
| 平方 | `q = RN32(s * s)`，无效 lane 的 s 和 q 均置 +0 | 窄平方，或平方后才让毒值进入归约 |
| 归约 | 仅沿列求和；identity 为 F32 +0，每个 combine 为 F32 加法 | 窄 accumulator、跨行归约、固定宿主左折叠答案 |
| 均方 | `a = RN32(sum_q / F32(N))`，本范围 N 可精确转换 | 除 B、先除每个 q 再求和、以倒数乘法替换除法 |
| 稳定项 | `d = RN32(a + epsilon32)` | 省 epsilon、改成 sqrt 后相加、按输入 dtype 选默认值 |
| 平方根 | `t = RN32(sqrt(d))` | approx sqrt 或未登记的误差模式 |
| 归一化 | `v = RN32(s / t)` | rsqrt 后乘 s，或把 gamma 提前乘入 s |
| 权重 | `z = RN32(v * gamma[j])` | gamma 轴错、漏最后一列、v 提前窄化 |
| 存储 | F32 存 z；窄输出仅做 `RN_D(z)` 一次，有效 extent 为 `[R,N]` | 多次转换、按 `[R,B]` 写出 |

归约顺序改变可使浮点结果不同，即使每次操作均符合 IEEE 754。
FMA 将乘加的两次舍入变为一次，也不能不加区分地替换独立平方与归约。
[NVIDIA 浮点说明](https://docs.nvidia.com/cuda/floating-point/index.html#operations-and-accuracy)。
Tile IR reduce 的具体求值顺序由实现决定；本提案允许合法 F32 加法树变化，
不要求与宿主左折叠或跨架构逐位相等。
[Tile IR reduce](https://docs.nvidia.com/cuda/tile-ir/13.4/sections/operations.html#cuda-tile-reduce)。

sqrt/div 的 nearest-even 与 approx 是不同属性，不能只看表达式或函数名判定。
[Tile IR sqrt](https://docs.nvidia.com/cuda/tile-ir/13.4/sections/operations.html#cuda-tile-sqrt)、
[divf](https://docs.nvidia.com/cuda/tile-ir/13.4/sections/operations.html#cuda-tile-divf)。
未来须检查真实录制 IR 的 dtype、舍入/FTZ 属性、归约 identity/维度、mask 和 store extent，
并核对装配产物。现有 `dev.sqrt` 包装和旧 F64 golden 不能单独证明新 F32 路线合规。
若当前 API/工具链不能表达或证明推荐属性，停在待裁决，不顺手改工具链或放宽合同。

## 4. 独立参考与一般误差模型

建议把参考分成两层，且均不调用被测工厂、解释器或同一归约实现：

1. **解析 exact 层**：用二进制有理数和整数推导 A1 至 A4、A6 的答案，
   证明平方、任意部分和、除 N、sqrt 和输出都精确；F32 逐位比较。
   零只判数值为零与有限性，负零位合同留待另裁。
   窄输出的 midpoint 用整数舍入器独立计算，不把宿主强制转换本身当唯一答案。
2. **一般层**：从字节解码，独立实现 RN32 的残差和与平方；以精确有理数求 `S = sum(q)`，
   再用高精度、带方向舍入的 sqrt/除法建立参考区间。
   F64 可用于诊断中心值；必须有误差证书，不能把一次 F64 左折叠称为精确实数答案。

对非负 q、无溢出/下溢、每个加法 nearest-even 的归约树，采用如下保守分析起点：

```text
u = 2^-24
g(k) = k*u / (1-k*u)
sum_q in [S*(1-g(N-1)), S*(1+g(N-1))]
```

这是本文在标准逐步相对舍入模型下的误差推导，不是设备测量。
每个非零输入沿树至多经历 N-1 次有影响的加法；加 +0 精确，不按 B 扩大分母或引入毒值。
公式必须由未来参考实现自检，检查非负性、正常范围及 `k*u < 1`。
再逐步传播 F32 除 N、加 epsilon、sqrt、s/t、gamma 乘法的舍入区间，
处理 s/gamma 负号时交换端点，零参考另判有限零，禁止相对误差除零。
区间以第 3 节已舍入的 s、q 为起点；原始数学公式另报偏差，避免把平方舍入重复计入。

设备实验前须固定每种 dtype/shape/epsilon 的语料摘要、参考版本、精度和逐 lane 允许区间。
F32 结果必须落在区间内；同时报告最大绝对误差、非零参考相对误差及违规 lane 数。
若要压缩为 atol/rtol，先从区间导出并记录数值，不能观察正确 kernel 后拟合。
目前这些一般容差数值与参考实现均为**待证**，不能套用 FA 的 2 ULP 或 N1a 的 `0.001`。

窄输出比较区间经 RN_D 后的可能位模式；若跨多个舍入单元，先标记不确定并停止该项签收，
提高参考精度或另裁误差合同，不能任意选一个邻值。A5 的解析 midpoint 必须独立精确通过。
一般层只有在正确候选有界且具名负控仍能失败后才可接受；
若宽区间吞掉负控，交付 no-decision，不能为通过测试删除该负控。

## 5. 具体输入构造与预期性质

以下都是拟议构造与解析推导，没有运行新设备实验。所有索引从 0 开始。
首轮形状为 `R in {1,3,65}` 与 `N in {1,255,256,257}` 的组合；
A3 单独使用 N=2，A5 使用 N=1。多行选择不同行号模式，禁止复制同一行后宣称覆盖行寻址。
gamma 默认全 1；显式写出的 epsilon 均能精确表示为 F32。

| ID | 输入、epsilon 与预期 | 对应故障 |
| --- | --- | --- |
| A1 常幅 | `x=0`，`residual=(-1)^(r+j)`，epsilon=3；每行 mean square=1，sqrt=2，`y=(-1)^(r+j)/2` | 漏 residual、跨行混合、除 B、省 epsilon |
| A2 零/消去 | 交替两行：全部 +0；`x=(-1)^j*(1+r/8)`、residual=-x（r 取 0/1）；epsilon=1，所有输出有限零 | 漏 residual、零行产生 NaN、epsilon 放错位置；附一行 A1 保持非零对照 |
| A3 相加边界 | N=2，x=[1,1]，residual=[d,-d]；BF16 用 `d=2^-8`，F16 用 `d=2^-11`；epsilon=`3-d^2`，gamma=1 | 提前窄化残差和或归一化值；应得 F32 `[1/2+d/2,1/2-d/2]` |
| A4 窄累加 | N=257，x=0、residual=3、epsilon=7，gamma=1；平方和=2313，均方=9，sqrt=4，输出全 3/4 | F16/BF16 accumulator 的最终和无法表示 2313，必须被 F32 exact 答案拒绝 |
| A5 输出边界 | N=1，x=0、residual=1、epsilon=3；对目标窄格式取显式尾数位 p（BF16=7，F16=10），gamma 依次 `1+2^(-p-1)` 及该值 `+/- 2^-23` | z 为 1/2 附近 midpoint 或两侧；独立 RN_D 位答案拒绝截断、ties-away 和 gamma 提前窄化；另做变号版 |
| A6 gamma 轴 | 用 A1，但 `gamma[j]=(-1)^j*(1+(j mod 4)/4)`，末列另设为 3；仍为精确半整数/八分格点 | gamma 行列混淆、漏 gamma、末列少读；最后一列必须逐行检查 |
| G1 一般有界 | `x=Q_D((-1)^(r+j)*(1/2+sin(17*r+3*j)/8))`、`residual=Q_D((-1)^j*(1/4+cos(5*r+7*j)/16))`，gamma=`RN32((-1)^j*(1+(j mod 7)/16))`；epsilon=`RN32(1e-5)` | 在冻结的上传字节上应用第 4 节；覆盖一般符号/幅度、行列寻址与 epsilon |
| G2 小幅 | x=0、residual=`(-1)^(r+j)*2^-8`，epsilon 分别为 `2^-16` 与 `2^-12`，使用 A6 gamma | epsilon 不可省且在 sqrt 内；两个独立参考不可共享一个默认 epsilon |

A3 中两项平方为 `1 +/- 2d + d^2`，均方为 `1+d^2`，加 epsilon 后精确为 4，
所以 sqrt 和除 2 均精确；所用数均可从实际 BF16/F16 输入构造。
这同时避免只用恒幅 N=1 而让归一化掩盖相加差异。
A4 以不可窄表示的最终和杀死窄累加，不依赖特定树的求和次序。
A5 先验算三个 z 跨越目标 midpoint 且 F32 可区分，再运行设备；输出转换档必须另行验收。

G1 生成器须固定版本并保存量化后的原始字节；跨宿主 libm 产生不同字节时，
以归档字节重放，不能把同一个随机种子或公式当作相同输入的证明。
G1 的输入绝对值分别在 `[3/8,5/8]`、`[3/16,5/16]`，端点在两种 D 中均精确；
量化后仍在这些区间内，残差和绝对值至少 1/16，避免用未裁决的 subnormal 输入充当一般语料。
G2 的 h、平方及 epsilon 均为正常范围，不借未裁决的 subnormal 行为触发失败。

## 6. 尾部毒值、哨兵与必须先失败的负控

为每行分配 stride=B 的输入 backing：前 N 列有效，`[N,B)` 逐列填交替 +Inf/NaN；
分配范围按候选最大合法访问推导，额外前后 guard 也保存字节。
逻辑 extent 仍为 `[R,N]`，用 stride 描述行间距，不能上传 `[R,B]` 后假称 tail mask 生效。
gamma 同样在 N 后放毒值。窄格式毒值直接按位构造，不经宿主实数转换。
正确候选必须屏蔽 x、residual 和 gamma 的尾列，并在归约前明确得到无效 q=+0。
数值毒值验证的是无效数据不流入有效结果；冗余保护中的单个 mask 丢失可能不可观察。
gamma 尾列若只参与被屏蔽的逐元素结果，毒值尤其无法单独证明其载入有 mask，须由 IR 审计拒绝。

输出 backing 每行 stride=B，前后各一段 guard；有效区和 `[N,B)` 都预置固定有限哨兵，
例如目标格式可精确表示的 -13，并先证明本语料的有效答案不会等于它。
逐 lane 检查有效答案、行内 padding、行间 guard 和末行后 guard，输入也做运行前后字节比较。
只在足额分配的 backing 内制造错误 extent，不能用越界非法访问冒充数值负控。

| 合法错误候选 | 必须拒绝它的 oracle | 需要保持绿的对照 |
| --- | --- | --- |
| 残差和先转 D；或 v 提前转 D | A3，F32 输出逐位 | A1 恒幅 |
| 平方先窄化再提升 | A3 的 q 不在 D 格点，F32 exact 输出必须变化 | A1 的平方=1 |
| 归约改为窄 accumulator | A4 | 小和可表示的 A1 子例 |
| 分母改为 B | N=255/257 的 A1 | N=256 的 A1 |
| 漏 residual | A1；A2 的消去行 | A2 的全零行 |
| 漏 gamma、按行读 gamma 或少末列 | A6，具名行列与末列断言 | gamma=1 的 A1 |
| 漏 epsilon；或 sqrt 后才加 epsilon | A1 与 G2；零行另查有限性 | 单独保留未变路径的 A6 权重断言 |
| 绕过 x 或 residual 尾列保护，令毒值 q 流入归约 | N=255/257 的毒值版本；有限性与区间检查 | N=256 无尾列版本 |
| 单独漏 gamma load mask 或冗余的单个 mask | 具名 IR 结构断言；不计作数值负控 | 正确 mask 的同形状 IR |
| 输出 extent 按 B 上整 | padding/guard 字节不变断言 | 有效 N 列的 A1 数值 |
| 截断/错 tie 的窄输出转换 | A5 的三个 midpoint 探针及变号版 | 精确可表示的 A1 窄输出 |

每个错误候选须先证明能合法录制、装配、启动，再报告具名失败断言、lane、实际/预期位模式。
按行误读 gamma 的负控只用 N>=255、R<=65 的 A6，使错误索引仍落在已分配 backing 内。
类型拒绝另列：非法输入/输出组合被拒，不能把编译失败计作数值负控通过。
正确候选随后在相同上传数据和产物审计下全绿；不受变异影响的对照须确实运行。
若某负控因尾列不可观察或输出窄化而变绿，回到 F32 主档检查并停止该项验收，不能扩大容差。

## 7. P4 后的接点、证据与停止条件

拟议实现接点为 [kernels.dawn](../scripts/tile-golden/kernels.dawn) 的独立新录制入口、
[tile-gpu-diff](../scripts/tile-gpu-diff/run.sh) 的独立宿主参考与 typed entry，
以及现有 matrix、golden 和设备对账流程；旧 F64 入口和答案保留原义。
这里只列未来位置，本 PR 不修改这些文件，也不新增可执行 oracle、语料或 ledger。
一行一 CTA 若无法用现有 load/mask、F32 reduce 和 store 表达，就停止首刀；
多 CTA、跨块 scratch 或新的 reduce body 能力另立范围，不夹带在 N3 中。

未来每次证据应绑定：source/tree、tile inputs、dtype 矩阵、R/N/B/stride、epsilon 位模式、
全部输入/gamma/输出初值摘要、录制 IR/bytecode/装配产物摘要、工具链版本与 flags、
实际 grid/extent、设备架构和匿名设备标识、参考版本、区间证书及负控结果。
同一设备产物同时接受结构审计与数值验收；宿主参考不复用工厂的索引或归约树。

以下任一项成立即停止：未获实施放行；推荐舍入属性不可表达/确认；有效 N 或 mask 含糊；
exact 解析例失败；正确候选落在冻结区间外；负控无法被拒；哨兵或输入改变；
一般参考或窄输出边界仍不确定；需要扩展为多 CTA；旧 F64 golden 发生未解释变化。
不通过调工具链、修改旧答案或套用其它家族容差解除这些停止条件。

## 8. 不做的事与理由

- 不实施 kernel、golden、可执行 oracle、语料、ledger 或工具链接线：当前交付仅为 proposed 文档。
- 不变更构建闭包、窗口形态、job/steps、steps lock、selector 或 native 控制记录：窗口仍冻结。
- 不做 LayerNorm、backward、bias、额外 residual 输出、原地接口或混合 dtype：需要不同公式或调用合同。
- 不做任意行宽、多 CTA、通用 reduce body、split-K：首刀只覆盖一行一 CTA 的有限边界。
- 不批准 rsqrt/approx、FMA 合并或提前窄化：它们会移动舍入点，须另有合同与可失败探针。
- 不作性能、跨设备逐位一致或任意 IEEE 输入正确性的声明：本次没有这些测量或边界证据。
