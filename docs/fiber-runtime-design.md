# 原生 `ctl` 轻量用户态纤程运行时设计（Phase 1A）

> 状态：current

## 1. 背景与目标

Dawn 原生后端的 `ctl` 一次性代数效果续延原以「每激活一条 OS `pthread` + 互斥锁/条件变量单接力棒乒乓」（`runtime/c/dawn_rt.c`）实现，存在两处数量级瓶颈：

1. **高切换与创建开销**：每次挂起/恢复至少触发两次 `futex` 系统调用与内核线程唤醒，单次乒乓切换耗时达数微秒；每次新 `ctl` 激活都需 `pthread_create` + `pthread_join`。
2. **OS 线程数与内核栈限制**：每条挂起续延独占一条内核线程，受 `threads-max`、`pid_max` 与 glibc 线程缓存碎片制约，无法支撑数千至上万并发挂起续延（也是后续 `epoll` 非阻塞网络反应堆的前置瓶颈）。

Phase 1A 在**零语言语法改动、零 `std/` API 改动、零 `Emit-Change`、零 GPU 区域改动**的前提下，将 Linux `x86_64` 的 `dawn_carrier` 载体替换为极简用户态栈切换纤程引擎，同时保留非 `x86_64` POSIX 的 `pthread` 回退路径与 `wasm32-wasi` 诚实拒绝路径。

## 2. 核心设计

### 2.1 x86_64 SysV ABI 极简上下文切换（`dawn_fiber_swap`）

在 `defined(__x86_64__) && !defined(__wasi__) && (defined(__linux__) || defined(__unix__))` 下启用 `DAWN_CTL_FIBER = 1`：

- 上下文结构 `dawn_fiber_ctx` 保存全部 SysV AMD64 ABI callee-saved 通用寄存器（`rbx`、`rbp`、`r12` 至 `r15`）、栈指针 `rsp`、返回地址 `rip` 以及浮点控制字 `mxcsr` 与 `x87 fcw`，全程 **0 次系统调用**，不依赖已废弃且每次触发两次 `rt_sigprocmask` 的 `ucontext`。
- 入口跳板 `dawn_fiber_trampoline` 显式声明 `.cfi_undefined rip` 并清零 `rbp`，经寄存器间接调用 `callq *%r13` 进入 `static` C 入口 `dawn_ctl_fiber_entry`，兼容 `-fPIE`/`-fPIC`/`-O0`/`-O2` 及 GCC/Clang，无符号导出污染。

### 2.2 `mmap` 保护页惰性提交栈与空闲栈池

- 每个纤程栈由 `mmap(NULL, DAWN_CTL_STACK_BYTES + page_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0)` 分配，并对最低 1 页施加 `mprotect(..., PROT_NONE)` 保护页拦截栈溢出。
- **保留 `DAWN_CTL_STACK_BYTES = DAWN_STACK_BYTES`（512 MiB 虚拟槽）**：既完整守住深度递归 `ctl` 契约（`ctl_deep_stack.dawn` 的 800 万层递归与 `native-cli-diff.sh` 第 11 路 15,000 层嵌套检查）以及 `ctl-live-contract/refuse.dawn` 在 `ulimit -v 4000000` 下的精确虚址拒绝语义，又因 `MAP_NORESERVE` 按 4 KiB 惰性缺页提交，使数千并发存活续延仅占用几十 MiB 物理 RSS。
- 非 ASan 构建维护最多 64 槽的单线程无锁静态栈池 `dawn_fiber_pool`，热路径复用纤程栈无需频繁 `mmap`/`munmap`；进程正常退出时由 `atexit` 统一 `munmap` 归还 OS。ASan 构建直接 `munmap` 释放，避免对大虚拟槽手工 `ASAN_UNPOISON_MEMORY_REGION` 引发影子内存膨胀。

### 2.3 每栈状态收拢与 Perceus RC / 展开不变量

将原先分散在 `_Thread_local`（`DAWN_STACK_LOCAL`）中的 8 个每栈变量（`dawn_handlers`、`dawn_inflight`、`dawn_uexc`、`dawn_unwind_target`、`dawn_ctl_discard_walking`、`dawn_ctl_discarding`、`dawn_ctl_discard_owed`、`dawn_ctl_discard_target`）收拢进 `dawn_stack_state`，挂在每条纤程（及主栈哨兵 `dawn_root_carrier`）上，通过 `dawn_stack_cur` 指针在切换时 O(1) 切换：

- **Perceus 非原子 RC 0% 额外税**：任意时刻域内仍严格仅有一条纤程运行，所有切换发生在协作点，非原子 `dawn_hdr.rc` 与无锁 Slab 分配器零改动。
- **`DAWN_OWN_FRAME`、`bracket`、`discard(k)` 与 `panic` 中继**：每条纤程栈底仍挂 `base` `dawn_handler`（`catches_panic = true`）。`_Unwind_ForcedUnwind` 永远只在同一纤程栈内从触发点展开至该纤程的 `base` 处理器，逐帧运行 `dawn_own_drop` 与 `bracket` 的 `release`，再通过激活记录把失败中继给驱动者，绝不跨越纤程栈边界。

### 2.4 LLVM ASan / UBSan / LSan 零误报协议

在 `DAWN_FIBER_ASAN` 启用时，严格按照 LLVM `compiler-rt` 规范配对调用：

- 普通挂起切出：`__sanitizer_start_switch_fiber(&from->asan_fake_stack, to->stack_bottom, to->stack_size)` -> `dawn_fiber_swap` -> 切回后 `__sanitizer_finish_switch_fiber(from->asan_fake_stack, ...)`。
- 首次进入新纤程：`dawn_ctl_fiber_entry` 首行调用 `__sanitizer_finish_switch_fiber(NULL, ...)`，并顺势捕获主 OS 线程的精确栈界 `stack_bottom`/`stack_size`。
- 纤程永久退出：`__sanitizer_start_switch_fiber(NULL, caller->stack_bottom, caller->stack_size)`，通知 ASan 销毁该纤程的 fake stack，杜绝 fake stack 泄漏。
- 配合 `dawn_ctl_live` 退出归零断言，实现 LSan 与挂起续延计数的双重零泄漏覆盖。

## 3. 实测 A/B 性能与规模数据

测试环境：Linux `x86_64`（Intel Xeon Platinum 8592+），`clang 18.1.3`（`-std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread`），同一份 Dawn 发射 C 源码分别以 `-DDAWN_CTL_FIBER=0`（旧 `pthread` 接力棒）与 `-DDAWN_CTL_FIBER=1`（新 `dawn_fiber_swap` 纤程 + 64 槽栈池）编译，每项计时取 5 轮中位数，输出结果逐字节一致：

| 基准项 | 旧 `pthread` 载体 | 新 `dawn_fiber_swap` 纤程 | 加速比 / 对比 |
|---|---|---|---|
| **单 `ctl` 100,000 次乒乓（含闭包分配与两次切换）** | `1,323.41 ms`（`13,234.1 ns/op`） | **`23.36 ms`**（**`233.6 ns/op`**） | **`56.66x`** |
| **5,000 次顺序创建 + 挂起 + 恢复 + 回收（命中栈池）** | `1,443.03 ms`（`288,606.1 ns/op`） | **`3.19 ms`**（**`638.8 ns/op`**） | **`451.80x`** |
| **并发 `1,000 + 5,000 + 10,000` 存活续延（半数 `resume` + 半数 `discard`）** | `5,468.14 ms`（`Threads: 10002`） | **`207.05 ms`**（**`Threads: 2`**） | **`26.41x`**，零新增 OS 线程 |
| **10,000 同时存活续延用户态 `VmRSS`** | `51,624 kB`（另加万条内核线程栈） | **`49,784 kB`**（约 `4.9 KiB/纤程`） | 无内核线程开销 |
| **1,000 并发存活续延（ASan + UBSan + LSan）** | （需千条线程） | **`Threads: 2`，`VmRSS: 62,168 kB`** | **0 泄漏、0 误报、0 UB** |
| **Perceus 非原子 RC 二叉树分配/遍历（无 `ctl`）** | `84.41 ms` | **`84.72 ms`**（`ratio = 1.0038`） | **0% 退化** |

全部既有门禁同期验真：`ctl-live-contract`（基线 + 全 6 个变异体 + `ulimit -v 4000000` 虚址拒绝 + ASan/LSan）全绿；`native-asan-tests.sh`（`std` 296 项 + `packages/web` 112 项）全绿；`spike-native` 全部 8 项 `ctl_*` 与 `recover_bracket`（含 `ctl_deep_stack` 800 万层递归与 `ctl_exit_real` 突然 `io.exit` LSan）双后端 + ASan 全绿。

## 4. 不做的（理由）

1. **本阶段不做 `epoll` 非阻塞网络与 `std/net`**：Phase 1A 专注以零接口变更替换 `ctl` 底层纤程载体并通过全部 57 项门禁与 ASan/UBSan/LSan 验真；非阻塞 `epoll` 反应堆留待 Phase 1B 独立交付。
2. **本阶段不缩减 `DAWN_CTL_STACK_BYTES` 默认虚拟上限**：在通用尾调用优化落地前，深度递归与编译器自举测试（`ctl_deep_stack.dawn` 800 万层、`native-cli-diff.sh` 15,000 层嵌套）需要 512 MiB 虚拟槽；物理内存已按 4 KiB 懒提交，不造成 RSS 浪费。
3. **本阶段不做 AArch64 汇编切换**：当前发布与 CI 均为 Linux `x86_64`，非 `x86_64` POSIX 平台安全回退既有 `pthread` 载体，待引入 AArch64 原生目标时再补约 25 行汇编。
4. **本阶段不做抢占式调度或跨线程共享堆**：保持 Perceus 非原子 RC 零原子税与单域单线程协作语义。
