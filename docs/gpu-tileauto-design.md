# `packages/tileauto`：声明式 GPU Autotuner 与双层内容寻址缓存设计

> 状态：**current**（2026-12-19 设计并落地）。面向纯 Dawn GPU 算子栈，在独立源码包
> `packages/tileauto` 中实现声明式瓦片配置空间、N20 四条实卡硬件护栏、双层内容寻址磁盘缓存
> （Cubin 缓存与 Autotune 决策数据库）及三阶段择优管线，通过 `effect TileAutoHost` 与底层硬件探测/计时解耦，
> 实现零 Java、双后端可测与后续 `std/gpu` 原语无缝对接。

## 1. 动机与包归属边界

N20 在 NVIDIA H200（`sm_90`）与 B200（`sm_100`）实卡上的 70 余组冷 L2 扫描表明：
单靠手工静态启发式表必然在跨架构或新算子核上踩坑（例如 `occupancy=2` 在 B200 加速而在 H200 溢出腰斩至 `0.34x`，
`cga=2` 在 B200 BF16 逼近 cuBLAS `99.2%` 却在 B200 MXFP8 暴跌 `2.55x`）。
同时，`packages/tileir/src/asm.dawn` 刻意保持无状态，将按字节码与汇编器版本建键的磁盘缓存留给上层调用方。

因此新增独立包 `packages/tileauto`，而不放入 `packages/tileref` 或 `std/gpu`：

1. **不放入 `packages/tileref`**：`tileref` 是独立的数值第二意见，受契约严格禁止依赖 `tileir`。
2. **不放入 `std/gpu`**：`std/gpu` 定位为精简 AOT cubin 运行时，不感知 `TileProg`、`tileiras`、`sha2` 与 `json`，
   且位于 `scripts/tile-gpu-diff/inputs.py` 的 `TILE_PATHS` 公共底座内；`std/gpu` 未来仅需暴露薄底层原语
   （`device_info`、`kernel_attrs`、`cuEvent` 计时、`copy_bytes_from_host`）。
3. **独立包收益**：`packages/tileauto` 依赖 `tileir`、`sha2` 与 `json`（`json3 3.0.0`），位于 `TILE_PATHS` 之外，
   调整搜索空间、护栏或淘汰策略零触发 GPU 正确性台账重录；且 100% 纯 Dawn（零 `use java`），自动被
   `scripts/package-tests.sh` 与 `scripts/native-asan-tests.sh` 发现并在 JVM 与原生后端双通运行。

## 2. 配置空间与 N20 四条实卡硬件护栏（`config.dawn`）

`TileConfig` 描述单个算子候选配置：`id`、`bm`/`bn`/`bk`、`occ`（`occupancy`）、`cga`（`num_cta_in_cga`）、
`warps`（`num_worker_warps_per_cta`）、`group_m`（Group-M L2 swizzle 组宽）、`persistent`（持久化外循环开关）
与 `stages`（显式 `ViewHints.latency` 提示），并提供到 `tileir/dev.EntryHints` / `ViewHints` 的直接转换与
持久化偶数对齐网格计算 `persistent_grid_x`（覆盖 N20 负控 M6：`cga=2` 时网格 X 维须偶数对齐）。

`check_guardrails` 与 `filter_configs` 在进入编译与实测前执行结构合法性检查、架构门槛校验（`sm_8x` 禁 `cga > 1`，
`Fp8BlkGemm` 要求 `sm >= 90`，`Mxfp8Gemm` 要求 `sm >= 100`）以及 N20 实卡证伪的四条默认护栏（每条均可在 `GuardrailPolicy` 中显式覆盖）：

1. **N20 规则 1（禁止对 GEMM/MoE 硬塞 `ViewHints.latency`）**：实卡测得 `latency=3` 在 H200 倒退 `-18.7%`、
   在 B200 倒退 `-17.3%`；默认拒绝 GEMM/MoE 上任何非 `None` 的 `stages`，交由 `tileiras` 自动排程 TMA 流水级数。
2. **N20 规则 2（限制 `num_cta_in_cga > 1` 的误用）**：
   - 在 `Mxfp8Gemm`（`mma_scaled`）上，`cga=2` 在 B200 导致 `2.55x` 暴跌（`2,110 -> 827.9 TFLOPS`），默认拒绝；
   - 在 `sm_90`（H200）GEMM/MoE 上，`cga=2` 在 `128x128x64` 上倒退 `-25%`，默认拒绝（B200 `sm_100` BF16/FP8-blk 正常放行）。
3. **N20 规则 3（禁止对 MoE 与 H200 FP8-blk 强加持久化外循环）**：
   - `MoeGroupedGemm` 外包持久化循环在 H200 溢出 `536 B` 跌至 `0.58x`，在 B200 `tileiras 13.5.37` 下触发
     `cudaErrorMisalignedAddress`（716），默认拒绝；
   - `sm_90` 上的 `Fp8BlkGemm` 加持久化溢出 `152 B` 降速 `-10%`，默认拒绝。
4. **N20 规则 4（`sm_90` 无 TMEM 下的高占用率溢出护栏）**：
   - H200（`sm_90`）缺少 Blackwell 的独立 Tensor Memory（TMEM），在大型 MMA 瓦片（`bm * bn >= 16384`）上设
     `occ >= 2` 会把寄存器压至 `128`，引发 `152 B` 本地溢出并腰斩至 `0.34x`；默认在 `sm_90` 拒绝，在 `sm_100` 放行。

所有被剔除的候选均保留完整诊断原因列表（`RejectedConfig { config, reasons }`），并同步计入调优记录以便审计。

## 3. 双层内容寻址磁盘缓存（`cache.dawn`）

对齐 TorchInductor 与 TVM MetaSchedule 的分层缓存范式，将二进制汇编缓存与设备调优决策缓存彻底解耦：

1. **层 1：Cubin 磁盘缓存（`cubin_key`）**
   - 键公式：`sha256("dawn-tile-cubin-v1\n" ++ tileiras_ver ++ "\n" ++ arch ++ "\n" ++ flags ++ "\n" ++ len(tilebc) ++ "\n" || tilebc)`。
   - 路径：`<root>/cubins/<arch>/<tileiras_ver>/<key[0..2]>/<key>.cubin` 与 `<key>.meta.json`（含 `schema`、`key`、`arch`、`tileiras_ver`、`bc_sha256`、`local_size_bytes`、`shared_size_bytes`、`num_regs`）。
   - 任意 1 字节 `.tilebc`、`tileiras_ver`、`arch` 或 `flags` 变动立即切换键，零旧产物串用。
2. **层 2：Autotune 决策缓存（`tune_key`）**
   - 键公式：`sha256("dawn-tile-tune-v1\n" ++ op_id ++ "\n" ++ arch ++ "\n" ++ device_name ++ "\n" ++ shape_key ++ "\n" ++ dtype ++ "\n" ++ tileiras_ver ++ "\n" ++ candidate_space_hash)`。
   - 路径：`<root>/tuning/<arch>/<key[0..2]>/<key>.json`，记录获胜配置 `winner_id`、冷 L2 中位/最小/最大微秒、获胜者资源属性及全部候选的淘汰/实测明细。
3. **原子落盘与损坏安全恢复**
   - 写入统一在目标桶目录下用 `io.temp_file` 写完后 `io.rename` 原子发布（层 1 严格先发布 `.cubin` 再发布 `.meta.json`），异常路径删除临时文件，并发读者永不见半写文件。
   - JSON 读取统一调用 `json/parser.parse(text, duplicates: Reject)` 严格拒收重复键；凡文件缺失、截断、JSON 语法/重复键错误、`schema` 版本不匹配或键/架构字段不符，均静默按缓存未命中处理并由上层安全重建，绝不崩溃、绝不读脏缓存。

## 4. 三阶段择优管线与 `TileAutoHost` 效果抽象（`engine.dawn`）

### 4.1 硬件解耦接口：`effect TileAutoHost`

```dawn
pub effect TileAutoHost {
  fn device_caps() -> DeviceCaps
  fn assembler_version() -> String
  fn emit_bc(cfg: TileConfig, dev: DeviceCaps) -> Result[Bytes, String]
  fn assemble_and_inspect(bc: Bytes, dev: DeviceCaps, tileiras_ver: String) -> Result[(Bytes, KernelAttrs), String]
  fn probe_launch(cfg: TileConfig, cubin: Bytes) -> Result[Unit, String]
  fn bench_launch_us(cfg: TileConfig, cubin: Bytes, flush_bytes: Int) -> Result[Float, String]
}
```

通过 Dawn 原生代数效果隔离设备查询、汇编与发射：
- 单测与 CI 在无 GPU 环境下注入纯内存 handler 即可 100% 覆盖全部路径并精确断言每个阶段的调用次数；
- 待 `std/gpu` 落地 `device_info`、`kernel_attrs`、`cuEvent` 计时与 `copy_bytes_from_host` 后，只需约 40 行真实 CUDA 适配器 handler 即可原封不动上卡实测。

### 4.2 三阶段择优与运行模式

支持 `ModeTune`（默认：查决策缓存，未命中则跑三阶段并落盘）、`ModeCacheOnly`（生产/CI 零搜索模式，未命中 fail-closed 返回错误）与 `ModeOff`（跳过搜索与缓存，直接返回首个通过护栏的候选）：

- **Stage 0（护栏过滤）**：运行 `filter_configs`，被 N20 护栏拒绝的候选记为 `PrunedGuardrail`，不进入编译。
- **Stage 1（编译缓存 + 资源属性硬杀）**：生成 `.tilebc` 后优先查层 1 Cubin 缓存，未命中才调用 `assemble_and_inspect` 并写回缓存；若 `attrs.local_size_bytes > policy.max_local_bytes`（默认 `0`）记为 `PrunedSpill`，若 `attrs.shared_size_bytes > dev.max_smem_bytes` 记为 `PrunedSmem`，**零次试跑直接淘汰**。
- **Stage 2（单次安全熔断试跑）**：调用 `probe_launch(cfg, cubin)` 执行 1 次合法性/容差/超时探测，返回 `Err` 立即记为 `FailedProbe` 并熔断跳过，不进入 Stage 3。
- **Stage 3（冷 L2 多轮中位数择优）**：按 `l2_flush_bytes(dev, policy.l2_flush_min_mb)` 执行 `warmup_iters`（默认 `2`）次预热与 `bench_iters`（默认 `11`）轮计时（拒绝 `NaN`/`Inf`/`<= 0.0`），计算精确中位数、最小值与最大值；当两候选在 `tie_break_pct`（默认 `1.0%`）内打平时，优先选择 `num_regs` 更低、其次 `shared_size_bytes` 更低的配置；选出胜者后原子写入层 2 决策缓存。若所有候选均被淘汰，fail-closed 返回 `NoViableCandidate` 并附带全部候选淘汰明细。

## 5. 不做的（理由）

1. **不在本包直接耦合 `std/gpu` 的 CUDA 驱动符号**：底层 4 项 GPU 原语正在独立并行落地，通过 `effect TileAutoHost` 解耦可让核心缓存、护栏与三阶段引擎先行独立交付并在无卡 CI 中全量通过 JVM、Native 与 ASan/LSan 验真。
2. **不在本包引入搜索算法（贝叶斯优化/遗传算法）**：Tile IR 合法且零溢出的候选空间通常在 4 至 24 个配置之间，配合 N20 护栏与 Stage 1 零启动硬杀后，剩余候选在 2 至 6 个以内，确定性穷举加冷 L2 中位数既更快又可复现。
3. **不在本包内建缓存后台清理守护进程**：采用纯内容寻址目录布局，用户或 CI 可按需清空 `<root>` 或通过 `DAWN_TILE_CACHE_DIR` 隔离，不引入常驻进程或文件锁复杂度。
