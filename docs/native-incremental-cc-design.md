# 原生驱动提速与内容寻址目标文件缓存设计

> 状态：**current**（2026-12-19 设计并落地）。针对 `dawnc` 原生编译链路中的三处主热点落地零语义漂移优化：
> (1) `selfhost/src/c/infer.dawn` 将全程序轮询不动点改为轻量化预扫描加反向调用图 Worklist；
> (2) `selfhost/src/c/cdriver.dawn` 将 `split` / `write_split` 改为单趟游标扫描与流式写出，消除 30 MB 级重复拷贝；
> (3) `selfhost/src/nmain.dawn` 为原生 `build` / `run` / `test` 内建按内容寻址的 `.o` 目标文件缓存，
> 使改动单个函数体后的增量编译只重编受影响的少数翻译单元与链接。
> 原有基线行号指 `6c7b83e87`。

## 1. 基线实测与瓶颈分解

在 `6c7b83e87`（已含稳定无参名 C 原型输出）上，于 Intel Xeon Platinum 8592+、Linux x86_64、`clang 18.1.3` 环境，
用单核与 4 核 `taskset` 对自编译目标 `selfhost/src/nmain.dawn`（16 个翻译单元，C 文本总计 30,550,734 字节）实测基线如下：

| 阶段 / 命令 | 实测耗时（基线 `6c7b83e87`） | 备注 |
|---|---:|---|
| `dawnc emitc --split`（单核 3 次） | `20.814 s` / `20.849 s` / `20.634 s` | 含加载、检查、Core、RC、发射与切片 |
| `load_std` | `887 ms` | 内嵌标准库加载 |
| `load_target` | `2,322 ms` | 目标模块读取与解析 |
| `analyze` | `3,556 ms` | 类型、效果与借用检查 |
| `lower` + `reach` + `unalias` | `1,403 + 385 + 188 = 1,976 ms` | Core 降级、可达性与去别名 |
| `infer_modes` | `1,772 ms` | Perceus 借用模式不动点（优化目标 A） |
| `rc_module` | `5,245 ms` | Perceus 引用计数改写 |
| `quiet` + `emitc` | `246 + 2,971 = 3,217 ms` | 帧静默分析与 C 文本发射 |
| `cdriver.split`（仅内存切片） | `798 ms` | `str.split` + `str.split_once` + `++`（优化目标 B） |
| `cdriver.write_split`（含写盘） | `793 ms` | 17 个文件（`dawn_prog.h` + `tu00.c..tu15.c`） |
| `dawnc build selfhost`（`-O2`，4 核） | `135.271 s` | 约 `20.8 s` emitc + 约 `114.5 s` 串行 `clang -O2` |
| `dawnc build selfhost`（`-O0`，4 核） | `38.935 s` | 约 `20.8 s` emitc + 约 `18.1 s` 串行 `clang -O0` |

同时验证了等价性前提：对同一份 `selfhost` 切片，单命令 `clang -O2 ... tu00.c .. tu15.c dawn_rt.c -lm`
与逐 TU 编译 `clang -O2 ... -c tuNN.c -o <hash>.o` 再按固定顺序链接，在 `clang 18.1.3` 下生成的 ELF 逐字节完全一致
（SHA-256 `e5150bb9d4175ff2844fa2e7ef1d39da2a4265e1ec77ed6cfa34a58cf69cf28a`）。

## 2. 优化 A：`infer.dawn` 合并预扫描与反向调用图 Worklist

### 2.1 基线冗余来源

1. `infer_modes_forced` 在进入不动点前对全程序所有函数体执行两趟独立遍历：`pinned(ms)` 调用 `clo_expr` 找闭包目标，
   `rebuilt_adts(ms)` 复用完整的 `dm_expr`（分配 `owned` 集合、计算 `cex_ty` 与 `held`、查 `modes` 表与 `intr_owned_args`）却仅取 `built_acc`。
2. `while changed` 不动点在每轮遍历全程序全部函数，即使仅有少数被调函数在上一轮翻转了 `CBorrowed -> COwned`。
3. `Dm` 记录携带了仅用于 `rebuilt_adts` 的 `built_acc` 字段，导致不动点内每个 `CCtor` 都会复制 `Dm` 并更新 `built_acc`。

### 2.2 落地设计

1. **单趟轻量化预扫描（`scan_expr` / `scan_stmt`）**：对每个函数体走一次穷举无通配的轻量遍历，同时收集：
   - 闭包目标 `pins`（与原 `clo_expr` 一致，包含 `CExtern` 回退分支）；
   - 重建 ADT 标签 `built`（收集 `CCtor` 与 `CUpdate` 构造的 `adt` id，直接遍历 `CUpdate` 的 `base` 与字段值，不再为 `update_as_ctor` 构造临时 `CCtor`）；
   - 直接/impl 被调键 `callees`（收集所有 `callee_mode_key(callee) == Some(k)`）。
2. **移除 `Dm.built_acc`**：预扫描完成后 `dm_expr` 只读 `d.built`，不再在 `CCtor` 分支写入 `built_acc`。
3. **反向调用图 Worklist**：
   - 按 `seed` 与 `forced` 建表后，仅对 `keyed(f)` 在 `table` 中的候选函数建立扁平数组 `cands` 与反向边 `rev: Map[(String, String), List[Int]]`。
   - 首轮对每个候选函数求值一次，仅当行发生变化（`diff == true`）时写回 `table` 并把 `rev[key]` 中尚未在队的调用者入 FIFO 队列。
   - Worklist 循环弹出调用者索引，若其当前行仍存在非 `fixed` 的 `CBorrowed` 位置则重算，发生变化时继续推入反向调用者。
4. **语义等价证明**：`dm_expr` 仅在 `CCall` 中读取 `d.modes`，模式格严格单调（`CBorrowed -> COwned`），
   任意函数行一旦全为 `COwned`（除 `fixed` 外）即不可能再翻转。故 Worklist 收敛到的最小不动点与全表轮询逐位相同，
   C 输出与原有 `dawn_prog.h` / `tu*.c` 逐字节一致，零 `Emit-Change`。

## 3. 优化 B：`cdriver.dawn` 单趟游标扫描与流式写出

### 3.1 基线冗余来源

原 `cdriver.split(text)` 在 30.55 MB 文本上：
1. 调用 `str.split(text, "\n" ++ TU_LEAD)`，底层 `std/cursor.find` 在全部 3,055 万字符上逐字调用 `cursor.starts_at` 与 `match_go`，并拷贝出 30.55 MB 的 `parts` 列表；
2. 对每个 `parts[i]` 调用 `str.split_once(parts[i], "\n")`，再拷贝一份近 30 MB 的 `body`；
3. 拼接 `"#include \"dawn_prog.h\"\n" ++ body ++ tail`，第三次拷贝 30 MB 文本；
4. `write_split` 先把完整 30 MB 的 `List[(String, String)]` 全部物化在内存中再写盘。

### 3.2 落地设计

1. **单趟游标扫描（`scan_markers` + `plan_split`）**：
   - 使用 `cursor.char(text, c)` 单循环扫过文本，仅当 `ch == 10`（`'\n'`）且下一字符为 `47`（`'/'`）时才调用 `cursor.starts_at(text, after_nl, TU_LEAD)`，跳过 99.9% 以上的无效前缀匹配。
   - 仅记录各分界行的游标对 `(nl, after_nl, after_lead, marker_nl)`，先校验全部 marker 序号与总数是否匹配 `emitc.tu_marker(k, n)`，报错文案与原实现逐字一致。
   - 对于有正文的单元，直接把 `cursor.slice(text, body_start, next_after_nl)`（含下一分界前的 `'\n'`）作为正文一次切出，免去 `str.split`、`str.split_once` 与 `++ "\n"` 三重拷贝；对相邻空单元等边界情形精确保持与原 `str.split_once` 一致的输出。
2. **流式写出（`write_split`）**：先完成全部 marker 校验与目标目录空/新建校验，再逐个切片写出 `dawn_prog.h` 与 `tu00.c..tuNN.c`，避免同时在内存中持有全部单元的副本。
3. **锚点保护**：`unit_lines` 函数保持完全不动，守住 `scripts/c-map/mutate.py` 锚点。

## 4. 优化 C：`nmain.dawn` 内建内容寻址 `.o` 缓存

### 4.1 缓存位置、开关与隔离契约

- 禁用开关：`DAWN_NO_CC_CACHE` 设为任意非空值（如 `DAWN_NO_CC_CACHE=1`，与 `DAWN_NO_INLINE_RC` 语义对称）时完全跳过缓存，退回原有单命令 `cc` 路径。
- 缓存目录解析顺序（`cc_cache_dir(target)`）：
  1. `DAWN_NO_CC_CACHE` 非空 -> `None`（关闭缓存）；
  2. `DAWN_CC_CACHE_DIR` 非空 -> `Some(dir)`（显式目录，对单文件与项目均生效）；
  3. 沿 `target` 向上查找最近的含 `dawn.toml` 祖先目录 -> `Some(project_root ++ "/.dawn/cache/cc")`（对齐项目内 `.dawn/` 忽略规则，不触碰 `$HOME/.dawn` 或 `$HOME/.cache`）；
  4. 否则（无 `dawn.toml` 的独立单文件或 `dawn test --stdlib`）-> `None`（保持原有单命令 `cc`，守住 `scripts/native-install-contract.py` 对单文件消费者的 `$HOME` 零写入契约）。
- 仅作用于原生目标（`wasm == false`）；Wasm 构建与 `cc_build_with` / `cc_build_packages` 显式无缓存入口保持原有单命令行为，既有 7 项 `cc_build_with` 单元测试零改动全通过。

### 4.2 缓存键设计（`v1/<2-hex-prefix>/<sha256>.o`）

每份翻译单元的缓存键采用 `sha2/sha256`（`selfhost/dawn.toml` 既有依赖，满足 `v0.107.0` 种子边界）覆盖全部影响目标文件字节的输入：

1. 格式版本标签：`dawn-cc-o-v1\n`；
2. 编译器指纹：`sha256("cc-v1\n" ++ cc ++ "\n" ++ <cc --version 输出>)`；
3. 完整编译标志串：`compile_flags`（含 `-std=c11`、优化级别 `-O0`/`-O1`/`-O2`、`-ffp-contract=off`、`-fwrapv`、`-fexceptions`、`-fno-strict-aliasing`、`-pthread`、可选 `-DDAWN_RT_INLINE_RC`、`-Wno-parentheses-equality`）；
4. 单元文件名：`name`（如 `tu00.c`、`dawn_rt.c`、`dawn_build_info.c`），防止不同单元因 `.file` 符号表项差异混用；
5. 头文件内容哈希：`sha256(dawn_rt.h)` 与 `sha256(dawn_ffi.h)`；
6. 共享程序头哈希：对 `tu*.c` / `main.c` 纳入 `sha256(dawn_prog.h)`；对不 `#include "dawn_prog.h"` 的 `dawn_rt.c` 与 `dawn_build_info.c` 记 `-`，使 `dawn_rt.o` 在全机所有 Dawn 程序间复用；
7. 单元 `.c` 源文本完整内容。

### 4.3 原子落盘、并发安全与只读降级

- 命中：检查 `io.exists(cached_obj)`，直接把 `cached_obj` 加入固定链接序列表，零 `cc -c` 调用。
- 未命中：
  1. 在同一文件系统桶目录 `bucket = <root>/v1/<prefix>` 下调用 `io.temp_file(bucket, "o-")`，避免跨文件系统 `EXDEV`；
  2. 编译 `compile_flags ++ ["-I", work, "-c", src_path, "-o", tmp_obj]`；
  3. 编译成功（`Ok(0)`）后执行 `io.rename(tmp_obj, cached_obj)` 原子发布（POSIX `rename(2)` 对并发读写安全，绝不暴露半写 `.o`）；若因极端竞争导致 `rename` 返回错误，则检查 `io.exists(cached_obj)` 优先复用，否则退回暂存目录内本地编译；
  4. 编译失败时删除 `tmp_obj`、保留 `work` 暂存目录供排查，并按原有 `cli_error` 格式退出；
  5. 若 `cc --version` 探测失败或缓存根目录不可写（如只读沙箱 `$HOME`），静默回退到原有无缓存单命令 `cc`（或桶目录不可写时回退到 `work` 局部 `.o`），绝不因缓存目录只读导致用户构建失败。
- 链接顺序严格固定为 `tu00.o .. tuNN.o`、`dawn_rt.o`、可选 `dawn_build_info.o`、原生包 `.o`、`-lm`，确保开启缓存与 `DAWN_NO_CC_CACHE=1` 产出逐字节相同的 ELF。

## 5. 实测对比

在 Intel Xeon Platinum 8592+、Linux x86_64、`clang 18.1.3` 环境下，使用相同 `--inline-rc` 选项构建基线（`6c7b83e87`）与优化后 `dawnc`，
于同一固定 CPU 核交错实测自编译目标 `selfhost/src/nmain.dawn`（16 个翻译单元，30,550,734 字节 C 文本）：

### 5.1 编译器前端/切片阶段对比（单核 `taskset -c 36`，交错复测）

| 指标 | 基线（`--inline-rc`） | 优化后（`--inline-rc`） | 加速比 / 降幅 |
|---|---:|---:|---:|
| `infer_modes`（2 次） | `2,508 ms` / `2,279 ms`（均值 `2,394 ms`） | `405 ms` / `420 ms`（均值 `413 ms`） | `5.80x`（`-82.8%`） |
| `cdriver.split`（2 次） | `578 ms` / `594 ms`（均值 `586 ms`） | `225 ms` / `138 ms`（均值 `182 ms`） | `3.23x`（`-69.0%`） |
| `cdriver.write_split`（2 次） | `567 ms` / `615 ms`（均值 `591 ms`） | `233 ms` / `146 ms`（均值 `190 ms`） | `3.12x`（`-67.9%`） |
| `infer_modes + write_split` 合计 | `2,985 ms` | `602 ms` | `4.96x`（`-79.8%`） |
| `dawnc emitc --split` 全流程（3 次交错） | `17.184 s` / `18.977 s` / `21.910 s` | `16.058 s` / `17.680 s` / `20.166 s` | `1.070x` 至 `1.086x`（`-1.13 s` 至 `-1.74 s`） |

17 份切片输出文件（`dawn_prog.h` 与 `tu00.c` 至 `tu15.c`）经 `sha256sum -c` 校验 17/17 与基线逐字节完全一致。

### 5.2 端到端 `dawnc build` 增量 `.o` 缓存实测（4 核 `taskset -c 36-39`，`clang 18.1.3`）

| 场景 | `-O2`（默认） | `-O0` | 缓存命中率与产物校验 |
|---|---:|---:|---|
| 关缓存（`DAWN_NO_CC_CACHE=1`） | `130.236 s` | `34.153 s` | 基线对照（单命令 `cc`） |
| 冷缓存（空 `DAWN_CC_CACHE_DIR`） | `130.972 s` | `34.434 s` | 写入 `18` 个 `.o`（`tu00..tu15` + `dawn_rt.o` + `dawn_build_info.o`），冷开销 `< 0.9%` |
| 单文件热构建（修改 `front/diag.dawn` 函数体） | `21.661 s`（**`6.01x`**） | `17.161 s`（**`1.99x`**） | **`16 / 18`（`88.9%`）命中**，仅重编 1 个受影响 TU 与 `dawn_build_info.o` |
| 零修改热重建 | `16.296 s`（**`7.99x`**） | `16.113 s`（**`2.12x`**） | **`18 / 18`（`100%`）命中**，仅执行链接 |

对 `-O2`（15 MB）与 `-O0`（17.7 MB）的冷缓存、零修改热重建及 `DAWN_NO_CC_CACHE=1` 产物执行 `cmp -s`，均逐字节完全相同。

## 6. 不做的（理由）

1. **不在本变更修改 `selfhost/src/c/emitc.dawn`**：`emitc.dawn` 与并发特性线存在并行改动，且不碰 `emitc.dawn` 即可在 `cdriver.dawn` 侧消除三重 30 MB 拷贝并保证 C 文本逐字节零变化；后续若需让 `emitc` 直接分块输出可作为独立后续切片评估。
2. **不修改 `scripts/cc-units.sh` 与 `.github/workflows/*.yml`**：`scripts/cc-units.sh` 属于自举构建器冻结闭包（`BUILDER_FILES`），CI 与自举构建链沿用其既有多进程并行契约；本变更仅加速面向用户的 `dawnc build` / `run` / `test` 驱动与编译器自身。
3. **暂不为 Wasm 目标启用 `.o` 缓存**：Wasm 构建自带 C++ EH shim / tag 单元与 `--target` 三元组探测，且主要为一次性站点产物构建；先聚焦原生高频迭代闭环，后续按需扩展。
4. **暂不引入常驻后台守护进程或跨进程缓存自动 LRU 清理**：保持 `dawnc` 无后台进程、纯单次调用的简洁架构；按内容寻址的 `v1/` 目录支持用户直接删目录或通过 `DAWN_CC_CACHE_DIR` 隔离清理。
5. **暂不在 `nmain.dawn` 内部并行拉起多个 `cc -c`**：当前 `std/io.Proc` 仅提供同步 `io.run`，待原生并发 `Spawn` / `Proc` 异步能力合入后再叠加并行未命中编译，与本 `.o` 缓存完全正交。
