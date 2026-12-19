# 原生运行时 Share-Nothing 域与 TLS 封装设计（Phase 2A）

> 状态：current

## 1. 背景与目标

在 Phase 1A（[fiber-runtime-design.md](fiber-runtime-design.md)）与 Phase 1B（[reactor-net-design.md](reactor-net-design.md)）落地后，单 OS 线程内的原生 Dawn 运行时已经具备微秒级用户态 `ctl` 纤程切换与非阻塞 `epoll` 网络反应堆。但 `runtime/c/dawn_rt.{h,c}` 中全部可变的单线程运行期状态（Slab 分配器元数据与虚址保留段、ADT/Array/字典统计计数器、trait 字典驻留表、作用域序号、用户态纤程调度链与栈池、`epoll` 网络句柄表等）仍以进程级静态全局变量形式存在，阻止了同一进程内多 OS 线程各自运行独立 Dawn 运行时实例。

Phase 2A 在**零语言语法改动、零 `std/` 表面改动、零 `Emit-Change`、零 GPU 运行时区域改动、零 Perceus 非原子 RC 原子化**的前提下，完成所有域内可变静态状态的 `struct dawn_domain` + 单 TLS 指针收拢，为后续 Phase 2B 多核 Share-Nothing 域与 `SO_REUSEPORT` 多核 Web 服务打下零竞争底座。

## 2. 核心设计

### 2.1 `dawn_domain_head` 与零位移热路径布局

在 `runtime/c/dawn_rt.h` 中定义 `dawn_domain_head`，强制将其置于 `struct dawn_domain` 偏移 0（`_Static_assert(offsetof(dawn_domain, head) == 0)` 与 `offsetof(dawn_domain, head.sl_head) == 0`）：

- **偏移 0 热前缀**：`void *sl_head[DAWN_SLAB_CLASSES]` 居首，紧随 `sl_lo`、`sl_span`、`domain_id`、`sl_refused` 与 11 个 RC/ADT/Array 观测计数器（`adt0_hits`、`adt0_missed`、`adt_reuse_*`、`adt_steal_*`、`array_with_*`、`array_steal_*` 及测试构建的 `adt_allocs`）。
- **紧凑热标量区**：在 `struct dawn_domain` 中紧接 `head` 放置 `sl_grid`、`ctl_top`、`ctl_pending`、`ctl_cur`、`stack_cur`、`ctl_live`、`ctl_discard_depth`、`ctl_dying`、`net_table`、`net_free_stack`、`net_cap`、`net_next_gen`、`net_free_top`、`net_high`、`dict_tab`、`scope_serial` 与 `reactor_state`，使热路径标量与 `sl_head` 共处同一 4 KiB 页与紧邻 L1 缓存行；体量较大的 `sl_cur/partial/empty[129]` 数组与 64 槽纤程栈池置于其后。
- **单 TLS 指针与 `initial-exec`**：对外仅暴露单一 TLS 指针 `dawn_dom`：
  - Linux 非共享 ELF（`defined(__linux__) && !defined(DAWN_RT_SHARED)`）：`_Thread_local dawn_domain_head *dawn_dom __attribute__((tls_model("initial-exec")))`；经 `clang 18.1.3 -O2` 实测链接器进一步松弛为 `local-exec` 单条指令 `mov %fs:-0x8, %rcx`，零 `__tls_get_addr` 调用。
  - 共享库构建（`-DDAWN_RT_SHARED`）或其他 POSIX 平台：标准 `_Thread_local dawn_domain_head *dawn_dom`。
  - `wasm32-wasi` 单线程目标：普通全局指针 `dawn_domain_head *dawn_dom`，无线程库依赖。
- **单线程零接入成本**：静态根域 `dawn_root_domain` 编译期完成 `.head.domain_id = 0`、`.stack_cur = &dawn_root_domain.root_stack_state` 与 `.net_next_gen = 1` 初始化，主线程与 `dawn_rt_main` 启动的大栈线程默认即绑定至 `dawn_root_domain.head`，无需任何初始化热路径分支。

### 2.2 每域惰性 `mmap` Slab 与跨域误释放防线

- **512 KiB `sl_grid` 惰性 `mmap`**：原 512 KiB 静态数组 `dawn_sl_grid[DAWN_SL_SLOTS]` 改为指针，在 `dawn_sl_reserve()` 首次分配时与 1 GiB `MAP_NORESERVE` 保留段一并 `mmap`（小工具与短生命周期域零预占 RSS），在 `dawn_domain_destroy()` 中对称 `munmap` 归还内核，使 `sizeof(struct dawn_domain)` 保持在约 7 KiB。
- **冷路径跨域 `dawn_free` / `dawn_sl_realloc` 守卫**：仅在 `DAWN_SLAB_ACTIVE == 1` 下维护受互斥锁保护的冷路径 `dawn_domain_reg` 活跃保留段表及原子计数 `dawn_active_domains`。单域程序执行 `dawn_free(p)` 慢路径（`!DAWN_SL_MINE(p)`）时仅做一次宽松原子读取（预测不成立直接跳过，零锁开销）；多域运行中一旦跨域释放另一活跃域的 Slab 块，立即向 `stderr` 报告所属域编号与调用域编号并调用 `abort()` 阻断，防止将 Slab 地址误交 libc `free`。

### 2.3 域生命周期与冷路径进程级同步

提供三个 C 运行时原语：`dawn_domain *dawn_domain_init(void)`、`void dawn_domain_destroy(dawn_domain *d)` 与 `uint32_t dawn_domain_id(void)`：

- `dawn_domain_init()` 通过底层 libc 封装 `dawn_sys_calloc` 分配并绑定新域、原子分配唯一 `domain_id >= 1` 并绑定当前线程的 `dawn_dom`。
- `dawn_domain_destroy(d)` 忽略 `NULL` 与 `&dawn_root_domain`，按序清理 `reactor_state`、释放本域 trait 字典表及条目（非根域不调用 `DAWN_LSAN_OWN`，确保 LSan 真实校验零泄漏）、排空本域纤程栈池并断言 `ctl_live == 0`、关闭并释放本域 `net_table`/`net_free_stack`、将本域 11 项 RC 统计原子汇总进进程级 `dawn_rc_stats_retired`（保证 `DAWN_RC_STATS=1` 退出输出覆盖工作域）、注销并 `munmap` 本域 Slab 保留段与 `sl_grid`，最后恢复 `dawn_dom` 至根域并释放 `d`。
- **冷路径进程级共享状态同步**：
  - `atexit` 注册（`dawn_rc_stats_dump`、反应堆保留根清理回调、`dawn_ctl_report`）改用 `pthread_once` 保证并发初始化只注册一次；
  - `dawn_fiber_page_size()` 改用宽松原子读写缓存页大小；
  - `dawn_stdin_skip_lf` 由冷路径 `dawn_stdio_mu` 保护；
  - `dawn_spawn_table` / `dawn_spawn_next_gen` / `dawn_spawn_sig_installed` 由冷路径 `dawn_spawn_mu` 保护（阻塞 `waitpid` 前释放锁，避免死锁）；
  - 非 `DAWN_CTL_FIBER` 回退路径（如非 x86_64 POSIX 或 TSan 构建）在 `dawn_carrier` 中携带所属 `dom` 指针，载体线程入口自动继承发起域的 `dawn_dom`。

## 3. 实测单核 A/B 性能与多核消毒器验证

### 3.1 固定单核配对基准（`origin/main` 对比 Phase 2A）

测试环境：Linux `x86_64`（Intel Xeon Platinum 8592+），`clang 18.1.3`（`-std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread`，`dawnc` 附加 `-DDAWN_RT_INLINE_RC`），同一份 Dawn 发射 C 源码分别链接 `origin/main` 与 Phase 2A 的 `runtime/c/dawn_rt.{h,c}`，绑定单一空闲物理核（`taskset -c`），交替 A/B 运行 5 至 11 轮取中位数，全部工作负载输出逐字节一致（`selfhost` 发射 C 亦逐字节一致）：

| 基准项 | `origin/main` 中位数 | Phase 2A 中位数 | 变化幅度 | 轮次与备注 |
|---|---|---|---|---|
| **`rbtree`（`slab-bench x8`）** | `436.66 ms` | **`431.76 ms`** | **`-1.12%`** | 7 轮交替，`taskset -c 12`，全部 7 轮均快于基线 |
| **`binarytrees`（深度 20 + 32x17）** | `127.71 ms` | **`128.36 ms`** | **`+0.51%`** | 7 轮交替，`taskset -c 12` |
| **`selfhost`（`dawnc emitc nmain.dawn`）** | `16,630.32 ms` | **`16,738.91 ms`** | **`+0.65%`** | 5 轮交替，`taskset -c 12`，发射 C 逐字节一致 |
| **`ctl` 纤程乒乓（100 万次挂起/恢复）** | `252.17 ms` | **`251.53 ms`** | **`-0.25%`** | 9 轮交替，`taskset -c 244` |
| **`std/net` Keep-Alive（64x128 = 8,192 请求）** | `318.40 ms`（CPU `233.73 ms`） | **`319.06 ms`**（CPU `235.12 ms`） | **`+0.21%`**（CPU `+0.60%`） | 11 轮交替，`taskset -c 244` |

五项单核核心基准变化均控制在 `-1.12%` 至 `+0.65%` 内，全部满足 `< 1%` 零回退目标，验证了 `initial-exec`（链接期松弛为 `local-exec`）单 TLS 指针加偏移 0 紧凑布局的零开销承诺。

### 3.2 多线程消毒器与既有契约验证

- **多线程独立域测试（`scripts/rc-contract/domain_tls_test.c`）**：4 条 POSIX 线程并行执行 2 轮 `dawn_domain_init` -> Slab/ADT/reset-reuse/`adt0`/Array/字典驻留/作用域键/`ctl` 续延（含恢复与 `discard` 强制展开）/独立 `epoll` + TCP 回环 -> `dawn_domain_destroy`，外加双向（根域->工作域、工作域->根域）跨域 `dawn_free` 触发 `SIGABRT` 的 `fork` 死亡测试。在 `gcc 13.3.0` 与 `clang 18.1.3`（`-Wall -Wextra -Werror`）下同时通过普通 `-O2`、**ASan + UBSan + LSan**（0 泄漏）、**ASan + `-DDAWN_SLAB_FORCE`**（手工毒化 + 跨域守卫）以及 **TSan（Slab 启用与 `-DDAWN_NO_SLAB` 双腿，0 数据竞争）**，且 `wasi-sdk-34`（`wasm32-wasip1 -mexception-handling`）`-Wall -Wextra -Werror` 零告警编译通过。
- **全套原生契约与自举**：`scripts/native-fixpoint.sh`（`A == B == C` 逐字节固定点）、`rc-contract`（含全部 34 项变异体与 `domain_tls_test`）、`ctl-live-contract`（全部 6 项变异体）、`imm-contract`（全部 16 项变异体）、`adt-reuse-contract`（全部 8 项变异体）、`native-selfhost-tests.sh`、`dawnc test packages/web`（112/112）与 `native-asan-tests.sh`（`std` 298 项及全部 16 个包）全部通过；`scripts/tile-gpu-diff/inputs.py` 摘要保持 `3e193be15c00` 与 `origin/main` 逐字节一致。

## 4. 不做的（理由）

1. **本阶段不公开 Dawn 语言层多核 API（`std/domain`、`Channel` 或 `spawn_domain`）**：Phase 2A 专注以零语言/标准库变更将全部 C 运行时可变状态重构至 `struct dawn_domain` 并通过 TSan/ASan/LSan 与单核零回退验证；面向用户的多核域接口、跨核字节拷贝通道与 `SO_REUSEPORT` 多核 Web 调度留待 Phase 2B 独立交付。
2. **本阶段不将 `dawn_hdr.rc` 原子化**：Share-Nothing 域模型禁止跨核共享活体堆指针，单域内仍严格维持非原子 Perceus RC 与零原子税；跨核误释放由冷路径 `dawn_domain_reg` 守卫拦截。
3. **本阶段不改动 `DAWN_RT_GPU_BEGIN..END` 内的 CUDA 驱动上下文**：GPU 上下文属于进程级设备资源且受 GPU 实卡台账摘要锚定，保持逐字节不变以避免不必要的 GPU 台账失效。
4. **本阶段不重写 `dawn_io_run` 的同步信号接力状态**：`dawn_io_run` 为面向单线程 CLI 驱动的同步前台子进程接口，多核后台子进程并发已由受 `dawn_spawn_mu` 保护的 `dawn_io_spawn_*` 承担。
