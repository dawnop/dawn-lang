# GPU 两层内容寻址增量账本设计（L0）

> 状态：**current**。本文档定义 GPU Layer-2 真机账本（`scripts/tile-gpu-diff/`）从单文件整仓重跑演进为两层内容寻址增量账本（`shared_base_hash` 与 `family_hash[k]`）的密码学模型、目录边界、失败闭环校验协议与兼容性契约。

## 1. 背景与问题

截至 N8（`splitkv`），`scripts/tile-gpu-diff/run.sh` 将历史全部 30 余组核心算子家族与新增生产算子（`f16gemm`、`f32gemm`、`rmsnorm`、`softmax`、`rope`、`swiglu`、`gqafa`、`splitkv`）打包在同一串行脚本中，且以单一整目录摘要 `inputs.digest(HEAD)` 索引三张卡各自的一份单文件账本（`ledger.txt`、`ledger-sm90.txt`、`ledger-sm100.txt`）。

该单层模型带来三个工程瓶颈：

1. **线性膨胀的重跑税**：实测 N8 单卡录账耗时已升至约 `3.50 h`，其中约 `97.1%` 的时间用于重复重录从未改动过的历史家族。每新增一个算子家族，三卡录账成本都按全量家族数叠加。
2. **跨机器驱动耦合**：`scripts/tile-gpu-diff/inputs.py` 将 `scripts/tile-golden/` 整目录纳入摘要，导致升级 B200 的 `toolchain-sm100.txt` 驱动版本号也会无故令 `sm_86` 与 `sm_90` 的摘要失效。
3. **脚本与变异体单文件臃肿**：`scripts/tile-gpu-diff/run.sh` 已达 7,713 行，`scripts/tile-golden/mutate.py` 达 1,049 行，新增家族极易制造合并冲突并触发全量失效。

目标是在**零密码学强度折损、零 `.github/workflows/tile.yml` 20 分片破坏**的前提下，把单家族改动后的真机录账时间从数小时压低至单家族实跑时间（数分钟级），同时保持 `shared_base` 改动时自动失效全部家族的严格安全边界。

## 2. 两层内容寻址模型

所有参与 GPU 设备验证的输入文件划分为两个正交层级与两类显式排除集合：

### 2.1 `shared_base_hash(rev, toolchain_name)`

涵盖任何变动都可能影响全部算子家族的共享基础设施，计算 12 位小写十六进制 SHA-256 前缀：

- 共享后端与运行时源码：
  - `packages/tileir/**`（排除 `*.md`）
  - `packages/tileref/**`（排除 `*.md`）
  - `std/bytes.dawn`、`std/gpu.dawn`、`std/narrow.dawn`
  - `runtime/c/dawn_rt.c` 中 `=== DAWN_RT_GPU_BEGIN ===` 与 `=== DAWN_RT_GPU_END ===` 标记之间的精确切片（任一标记缺失即 fail-closed 报错退出）
- 共享测试与录制基建：
  - `scripts/tile-golden/kernels.dawn`（历史 `core` 与 N1 至 N9 共享录制入口；后续 N10 及以上新家族迁入 `scripts/tile-golden/families/<k>/`，不再触碰该文件）
  - `scripts/tile-golden/install-tileiras.sh`、`scripts/tile-golden/mutate.py`、`scripts/tile-golden/scaled-combinations.py`
  - `scripts/tile-gpu-diff/{families.json,inputs.py,run.sh,fold_verdict.sh,mutate.py,rounding.dawn,rounding_cases.py}`
- 单机工具链隔离切片：
  - 仅哈希当前目标卡对应的 `scripts/tile-golden/<toolchain_name>`（`toolchain.txt` 对应 `sm_86`，`toolchain-sm90.txt` 对应 `sm_90`，`toolchain-sm100.txt` 对应 `sm_100`），并额外哈希 `scripts/tile-golden/toolchain.txt` 中的 `wheel ` 钉选行（不含 `toolchain.txt` 自身的 `driver` 与 `gpu-name`）。
  - 由此保证：升级 B200 的 `driver` 仅使 `sm_100` 的 `shared_base_hash` 变化，完全不影响 `sm_86` 与 `sm_90`；升级共享 `tileiras` 版本或 wheel 钉选则同时令三张卡全部失效。

### 2.2 `family_hash(rev, family_id)`

针对 `scripts/tile-gpu-diff/families.json` 中注册的每个家族 `k`，确定性排序并哈希其专属文件集合与额外声明的只读依赖：

- 家族专属真机差分程序：`scripts/tile-gpu-diff/<family>_diff.dawn`
- 家族专属执行脚本：`scripts/tile-gpu-diff/families/<k>.sh`
- 家族专属变异体分片：`scripts/tile-golden/mutants/<k>.py`
- 家族专属核工厂源码（可选 `kernel_source`，L0-b）：未来新家族可在 `families.json` 声明 `"kernel_source": "scripts/tile-golden/families/<k>/kernels.dawn"`（省略时默认历史共享文件 `scripts/tile-golden/kernels.dawn`）。独立核源码自动归属该家族的 `family_hash[k]` 而不进入 `shared_base_tile`，从而新增或修改新家族的核工厂时零触发 `shared_base_hash` 与全部既有家族失效。
- 家族专属二进制 golden：`scripts/tile-golden/<stem>.tilebc`（以及未来家族目录 `scripts/tile-golden/families/<k>/**` 下除 `*.mlir`、`*.md` 外的全部文件）
- 家族专属跨家族只读引用（`extra_inputs`）：例如 `f32gemm` 复用 `f16gemm` 的通用 GEMM 变异体（`scripts/tile-golden/mutants/f16gemm.py`），通过 `extra_inputs` 纳入 `family_hash("f32gemm")` 而不产生重复归属。修改 `mutants/f16gemm.py` 会同时使 `f16gemm` 与 `f32gemm` 失效，而修改 `mutants/f32gemm.py` 仅使 `f32gemm` 失效。

### 2.3 顶层 Merkle 根向后兼容

`inputs.digest(rev="HEAD")` 保留原有的函数签名与 12 位十六进制输出格式，定义为：

```text
digest(rev) = sha256(
    shared_base_hash(rev, "toolchain.txt") + "\n"
    + "\n".join(f"{k}:{family_hash(rev, k)}" for k in sorted(families))
)[:12]
```

`scripts/tile-prep/coverage.py`、`scripts/tile-prep/full.py` 与 `.github/workflows/tile.yml` 的 20 个分片继续零改动消费 `inputs.digest()`。

### 2.4 无孤儿文件与无重复归属覆盖审计（`--audit-coverage`）

`inputs.py --audit-coverage` 对 `scripts/tile-golden/` 与 `scripts/tile-gpu-diff/` 下全部 git 跟踪文件强制执行严格划分检查：

1. **账本与文档排除**：`scripts/tile-gpu-diff/ledger.txt`、`ledger-*.txt`、`ledgers/**` 以及任意 `*.md` 不计入输入。
2. **显式非设备层文件**：Layer-0 文本 golden（每个 `<stem>.mlir` 必须与某个已注册家族拥有的 `<stem>.tilebc` 一一配对，孤立 `.mlir` 同样报错）、调试文本（`*.disasm`、`*.lines`）、拒绝语法样例（`*-rejected.dawn`、`*-rejected.expected`）及 `tile-golden/run.sh` 等离线层脚本显式列于 `families.json` 的 `non_device` 列表。
3. **单归属铁律**：其余每个文件必须且只能被 `shared_base`、`toolchains`、`non_device` 或某一个家族的 `owns` 命中一次。任何未登记的孤儿文件（哪怕是单个新 `.tilebc`、`.dawn`、`.py` 或 `.sh`）或被两个桶重复声明的路径，都会让 `--audit-coverage` 立即非零退出。

## 3. 分家族账本目录与行格式

历史单文件账本 `scripts/tile-gpu-diff/ledger.txt`、`ledger-sm90.txt`、`ledger-sm100.txt` 保持只读归档，不删除、不改写既有记录。

新分家族账本落盘于：

```text
scripts/tile-gpu-diff/ledgers/<gpu_name>/<family>.txt
```

其中 `<gpu_name>` 为 `sm_86`、`sm_90` 或 `sm_100`，每条记录格式为：

```text
<commit12> <YYYY-MM-DD> <driver> <tileiras> <gpu-name> <verdict> # base=<12hex> family=<12hex> <summary>
```

允许的 `<verdict>` 取值严格限定为三种：

1. `pass`：该家族在该卡上全部正例与设备负控通过。
2. `blocked:<kind>@<stage>`：驱动在加载或启动前按契约显式拒绝。
3. `skipped:arch_floor@<floor>`：**仅当** `families.json` 为该家族显式声明了 `arch_floor` 且当前卡计算能力严格低于该下界（如 `sm_86 < sm_90`）时方为合法；若某家族未声明更高 `arch_floor` 或当前卡已满足下界却记录 `skipped:arch_floor@...`，校验门立即 fail-closed 报错拒绝。

任何 `fail` 或未知结论均被 `--check` 与 `--check-all-cards` 拒绝。写入新行时采用临时文件复制加 POSIX 原子重命名，并在写入前确认当前工作树在 `shared_base` 与目标家族 `k` 的全部路径上无未提交改动（忽略 `ledgers/**`，以便单次 `--changed` 或 `--all` 顺序推进多个家族）。

## 4. `run.sh` 分发器与 `mutate.py` 拆分

### 4.1 `scripts/tile-golden/mutate.py` 分片加载

`scripts/tile-golden/mutate.py` 重构为轻量加载器，从 `scripts/tile-golden/mutants/{core,f16gemm,f32gemm,rmsnorm,softmax,rope,swiglu,gqafa,splitkv,crossentropy}.py` 合并字面量字典 `MUTATIONS`，并在加载期强制拒绝重复键。

同步扩展 `scripts/mutation-anchor-preflight.py`，当 `mutate.py` 存在同级 `mutants/*.py` 目录时，对每个分片模块逐一做 AST 字面量字典检查并校验跨分片键唯一，随后通过 `mutate.py` 原入口在内存中演练全部 274 项变异体，零弱化保持 `mutation-anchor-preflight.py` 与 `anchor-guard.py` 完整覆盖。

### 4.2 `scripts/tile-gpu-diff/run.sh` 分发模式

`run.sh` 保留原有环境准备辅助函数（`assemble_golden`、`build_native`、`verdict_of`、`device`、`asm_proj`、`rt_obj`），并将 10 个家族执行体拆入 `scripts/tile-gpu-diff/families/{core,f16gemm,f32gemm,rmsnorm,softmax,rope,swiglu,gqafa,splitkv,crossentropy}.sh`：

- `./scripts/tile-gpu-diff/run.sh --family <k> [--dry] [--toolchain <file>]`：仅编译并运行家族 `k` 的宿主差分程序、变异体与清洁运行，不装配无关的 354 个历史 `.tilebc` 与 `core` 变异体。
- `./scripts/tile-gpu-diff/run.sh --changed [--dry] [--toolchain <file>]`：查询 `inputs.py --changed`，若全部家族的 `ledgers/<gpu_name>/<k>.txt` 均与 `HEAD` 的 `base` 与 `family` 摘要匹配，则 0 编译、0 装配直接退出；否则仅重跑失配家族。
- `./scripts/tile-gpu-diff/run.sh --all [--dry] [--toolchain <file>]`（及无模式参数的默认行为）：按注册顺序依次执行全部家族并逐个原子落盘。
- `./scripts/tile-gpu-diff/run.sh --check`：无 GPU、无 `tileiras` 的纯密码学快速门禁（耗时 `< 0.5 s`），执行 `--audit-coverage` 并逐家族核验 `ledgers/sm_86/<k>.txt`。
- `./scripts/tile-gpu-diff/run.sh --check-all-cards`：跨 `sm_86`、`sm_90`、`sm_100` 三张卡执行同口径核验。

`scripts/tile-gpu-diff/fold_verdict.sh` 与 `scripts/tileinterp-diff/build.py` 同步指向 `scripts/tile-gpu-diff/families/core.sh` 以读取传统 30 组核心家族的数组与 `verdict_families` 定义。

### 4.3 按家族独立核源码分发（L0-b）

为避免 N10 及后续算子向既有单体 `scripts/tile-golden/kernels.dawn` 追加代码而改写 `shared_base_hash`：

- `scripts/tile-golden/run.sh` 通过 `families.json` 按 golden 名称查找所属 `kernel_source`：既有 10 家族仍零改动复用 `$work/clean`（`scripts/tile-golden/kernels.dawn`），声明独立 `scripts/tile-golden/families/<k>/kernels.dawn` 的家族则按需懒编译其独立暂存工程（连同同目录辅助 `.dawn` 模块），并在 `kernel_mutant_project` 中按 `mutate.py` 实际目标路径自动复制与回填变异文件。
- `scripts/tile-gpu-diff/run.sh` 提供 `prepare_family_proj` 与 `mutate_family_proj` 辅助函数，按 `inputs.py --kernel-source <fam>` 为独立家族编译和变异其专属 `families/<k>/kernels.dawn`，不再复制编译历史万行单体。

## 5. 自测与失败闭环保证

`python3 -B scripts/tile-gpu-diff/inputs.py --selftest` 在临时 git 仓库中独立验证 9 项必红/必绿控制：

1. 篡改 `shared_base` 任一文件，全部家族摘要关联失效。
2. 篡改单一家族文件，仅该家族摘要变化，其余家族保持不变。
3. 改动 `toolchain-sm100.txt` 中的驱动版本号，仅 `sm_100` 的 `shared_base_hash` 变化，`sm_86` 与 `sm_90` 不受影响。
4. 在 `scripts/tile-golden/` 或 `scripts/tile-gpu-diff/` 新增未登记孤儿文件，`--audit-coverage` 必红。
5. 两个家族重复声明同一路径，`--audit-coverage` 必红。
6. 删除某已注册家族的账本文件或最后记录行，`--check-ledgers` 必红。
7. 篡改账本最后一行 `verdict` 为 `fail` 或非法词，`--check-ledgers` 必红。
8. 对未声明更高 `arch_floor` 的家族伪造 `skipped:arch_floor@sm_90`，`--check-ledgers` 必红。
9. 新增独立家族（含 `scripts/tile-golden/families/<k>/kernels.dawn`、`.tilebc`、`.sh` 与 `families.json` 新条目），`shared_base_hash`（三卡）与全部既有 `family_hash` 逐字节不变、`--audit-coverage` 零孤儿零重复、`--changed` 精准仅命中该新家族；随后修改该独立 `kernels.dawn` 亦仅使该新家族失效。

## 6. H200（`sm_90`）真机增量录账实测验证

在 NVIDIA H200（`sm_90`，驱动 `580.95.05`，`tileiras 13.5.37`）上对增量分发链路进行了端到端实测，并与原单文件全量录账（N8 基线约 `3.50 h` / `12,600 s`）对比：

| 验证场景 | 实际执行家族 | 实测墙钟 | 相对原 `3.50 h` 全量加速 | 验证结果 |
|---|---|---:|---:|---|
| `--family rmsnorm` | 仅 `rmsnorm`（11 项负控 + 60 项正例） | `376.04 s`（`6.27 min`） | `33.5x` | `pass`，原子写入 `ledgers/sm_90/rmsnorm.txt`（`exact=43 tolerance=17`） |
| `--family splitkv` | 仅 `splitkv`（11 项负控 + 68 项正例） | `382.86 s`（`6.38 min`） | `32.9x` | `pass`，原子写入 `ledgers/sm_90/splitkv.txt`（`exact=30 tolerance=38`） |
| `--changed --dry`（单改 `f16gemm_diff.dawn`） | 仅 `f16gemm`（`1/9`，8 项负控 + 正例） | `576.85 s`（`9.61 min`） | `21.8x` | 精准选中并仅重跑 `f16gemm`，`pass` |
| `--changed`（无改动） | `0/9`（全部跳过，0 编译、0 装配） | `0.183 s` | `> 68,000x` | `PASS changed: all 9 registered families are up to date` |
| `--changed`（改动 `std/gpu.dawn`） | 全部 `9/9` 家族失效 | 调度判定 `< 0.2 s` | 保守全量重跑 | 自动命中 `core..splitkv` 全部 9 个家族 |
| `inputs.py --check-ledgers`（9 家族 + 覆盖审计） | 纯离线密码学核验（无 GPU） | `0.122 s` | 远低于 `0.5 s` 预算 | 9/9 家族摘要与覆盖审计全部通过 |

## 7. 不做的（理由）

- **不在 L0 改动 `.github/workflows/tile.yml` 或 `steps.lock.json`**：通过保留 `inputs.digest(rev)` 12 位 Merkle 根与 `./scripts/tile-gpu-diff/run.sh --check` 原有 CLI 入口，零风险兼容 20 个 `tile-golden` 分片与外部门禁步锁。
- **不在 L0 拆分已有 `scripts/tile-golden/kernels.dawn`**：该文件承载 `core` 与 N1 至 N9 的已验 golden；先在 `inputs.py` 中将其归入 `shared_base` 保障绝对安全，并为未来 N10 及以上家族原生支持 `scripts/tile-golden/families/<k>/` 独立目录，避免大规模无收益搬迁。
- **不删除历史单文件账本 `ledger.txt`、`ledger-sm90.txt`、`ledger-sm100.txt`**：保留为只读历史审计轨迹，新记录写入 `ledgers/<gpu_name>/<family>.txt`。
- **不引入外部依赖或后台守护进程**：全部哈希计算、覆盖审计与账本核验使用 Python 3 标准库加 `git` 子进程完成，确定性高且 `< 0.5 s` 可完成。
