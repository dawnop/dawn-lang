# `std/io` 原生进程并发原语设计 (`effect Spawn` + `Child` + `with_child`)

> 状态: **current**。对应实现: `std/io.dawn`、`runtime/c/dawn_rt.{h,c}`、`selfhost/src/check/types.dawn`、`selfhost/src/ir/{lower,interp}.dawn`、`selfhost/src/c/emitc.dawn`、`selfhost/src/jvm/{emit,rtclasses}.dawn`。

## 1. 动机与问题背景

`std/io` 既有的 `io.run(argv, out_path, err_path) -> Result[Int, ForeignError] !Proc` 是单子进程阻塞接口: 每次调用只能启动一个子进程并等待其退出。这使得纯 Dawn 程序 (尤其是自举原生驱动 `selfhost/src/nmain.dawn` 在编译 `cdriver.split` 产出的 16 个 C 翻译单元 `tu00.c..tu15.c` 以及多包 C FFI 桩时) 只能串行调用 `cc`, 必须依赖外部 shell 包装器 (`scripts/cc-units.sh` 与 `xargs -P`) 才能并行编译。

根据前期调研与实测 (`docs/c-tu-split-design.md` 及原生测试并行化基线), 16 个 C 翻译单元在 4 核并行下相对串行 `cc` 可获得 3.7x 至 4.7x 的构建提速。为了让纯 Dawn 程序与后续推进种子后的 `nmain.dawn` 直接获得安全、可控的多子进程并发能力, 需要在 `std/io` 提供最小完备、防僵尸、零管道死锁的进程并发原语。

## 2. 为什么新增独立 `effect Spawn` 而不修改 `effect Proc`

1. **零破坏既有效应处理器**: `compiler-plan/src/procmem.dawn` 及其他消费者已为 `effect Proc` 编写了只含 `proc_run` 一条操作的 `with handle Proc` 处理器。直接往已发布的 `effect Proc` 追加操作会破坏既有处理器并触发两代种子桥接阻塞。
2. **职责正交**: `Proc` 表达「单次同步执行一个外部命令」; `Spawn` 表达「多子进程并发启动、按完成顺序回收 (`spawn_wait_any`) 与显式终止 (`spawn_kill`)」。两者互不干扰, 既有 `io.run` 与 `with_proc_real` 保持 100% 不变。

## 3. 为什么首版只支持文件与 `/dev/null` 重定向, 不做双向管道

Dawn 当前执行模型为单线程。若暴露裸双向 `Stdio::Pipe`, 子进程写满操作系统 64 KiB 管道缓冲区而父进程又在等待退出或写 stdin 时必然触发经典死锁; 避免死锁需要后台读线程或全套异步 `poll` 流式缓冲层。而编译器并行驱动 `cc`、批量工具任务池等核心并发场景均天然将子进程诊断输出落盘或继承 stderr, 无需流式管道。因此首版 `Stdio` 仅提供 `Inherit`、`Null` 与 `File(path: String)`, 从设计上彻底杜绝 64 KiB 管道死锁。

## 4. 公开 API 契约 (`std/io`)

### 4.1 数据类型

- `pub opaque type Child = Int`: 不透明子进程世代句柄, 继承底层 `Int` 的 `Eq`/`Hash`/`Ord` 以便从活跃集合中匹配 `wait_any` 返回的已完成句柄或用作 `Map` 键, 不向外部暴露 OS PID; 另提供 `pub fn child_from_id(id: Int) -> Child` 供模块外测试替身构造假句柄 (若传给 `with_spawn_real`, 世代表校验返回 `"proc.invalid_handle"`)。
- `pub type Stdio = | Inherit | Null | File(path: String)`: 子进程 `stdin` / `stdout` / `stderr` 重定向模式。
- `pub type ExitStatus = | Exited(code: Int) | Signaled(sig: Int)`: 子进程退出状态。
- `pub type SpawnSpec` 及默认构造器 `pub fn spawn_spec(argv: List[String]) -> SpawnSpec` (配合记录更新语法 `SpawnSpec { ..spawn_spec(argv), ... }` 覆盖字段):
  - `argv: List[String]`
  - `stdin: Stdio` (默认 `Inherit`)
  - `stdout: Stdio` (默认 `Inherit`)
  - `stderr: Stdio` (默认 `Inherit`)
  - `cwd: Option[String]` (默认 `None`, 非空路径时在子进程内切换工作目录)
  - `env: List[(String, String)]` (默认 `[]`, 非空时在继承父进程环境的基础上覆盖或追加对应键值)

### 4.2 效应与公开函数

- `pub effect Spawn`:
  - `fn spawn_start(spec: SpawnSpec) -> Result[Child, ForeignError]`
  - `fn spawn_wait(child: Child) -> Result[ExitStatus, ForeignError]`
  - `fn spawn_wait_any(children: List[Child]) -> Result[(Child, ExitStatus), ForeignError]`
  - `fn spawn_kill(child: Child) -> Result[Unit, ForeignError]`
- 效应之上的公开包装函数 (将输入校验放在效应接缝之上, 使测试替身与生产处理器行为一致):
  - `pub fn spawn(spec: SpawnSpec) -> Result[Child, ForeignError] !Spawn`: 校验 `argv` 非空 (`"io.no_program"`)、`cwd` 不为 `Some("")` (`"proc.invalid_cwd"`)、`File("")` 非空 (`"proc.invalid_stdio_path"`)、`env` 键名非空且不含 `'='` (`"proc.invalid_env"`), 通过后调用 `spawn_start(spec)`。
  - `pub fn wait_child(child: Child) -> Result[ExitStatus, ForeignError] !Spawn`
  - `pub fn wait_any(children: List[Child]) -> Result[(Child, ExitStatus), ForeignError] !Spawn`: 校验 `children` 非空 (`"proc.empty_wait_set"`), 通过后调用 `spawn_wait_any(children)`。
  - `pub fn kill_child(child: Child) -> Result[Unit, ForeignError] !Spawn`
  - `pub fn with_child[T, !e](spec: SpawnSpec, body: fn(Child) -> T !Spawn !e) -> Result[T, ForeignError] !Spawn !e`: 基于内建 `bracket` 的结构化进程作用域。`body` 正常返回 (无论是否已显式 `wait_child`)、提前 `panic` 或 `ctl` 触发 `discard(k)` 时, 释放器均自动执行 `spawn_kill(child)` 与 `spawn_wait(child)`; 若 `child` 已被回收, 世代句柄校验安全返回 `proc.already_reaped` 并被忽略, 不会误杀复用 PID 的其他进程, 也不遗留僵尸进程。
  - `pub fn with_spawn_real[T, !e](body: fn() -> T !Spawn !e) -> T !io`: 生产处理器, 委托 4 个 std 内部 `!io` 原语 (`io_spawn_start`、`io_spawn_wait`、`io_spawn_wait_any`、`io_spawn_kill`)。

## 5. 运行时架构: 世代句柄、防 ABA、子集回收与跨后端矩阵

### 5.1 原生 C 运行时 (`runtime/c/dawn_rt.{h,c}`, 严格位于非 GPU 区)

1. **世代槽位表 (`DAWN_SPAWN_MAX = 256`)**:
   - 每个槽位保存 `pid_t pid`、`uint32_t gen`、`bool active`、`bool exited`、`int64_t exit_encoded`。
   - 64 位句柄编码为 `((uint64_t)slot << 32) | gen`, 其中 `gen` 从 `1` 单调递增且永不为 `0`。
   - 查找时: `handle <= 0`、槽位越界或 `gen == 0` 或 `gen >= next_gen` 返回 `"proc.invalid_handle"`; 槽位未激活或槽位当前 `gen != handle.gen` 返回 `"proc.already_reaped"`。彻底杜绝二次 `wait`、回收后 `kill` 与 OS PID 复用 ABA 误杀。
2. **进程启动 (`posix_spawnp` + 可移植 `cwd` 分支)**:
   - 启动前 `fflush(stdout)`, 校验 `argv`/`env`/`cwd`/路径均无内嵌 NUL, 校验 `cwd` 为已存在目录 (`stat` + `S_ISDIR`)。
   - 未指定 `cwd` 时走 `posix_spawnp` 配合 `posix_spawn_file_actions_addopen` 绑定 `Null` (`/dev/null`) 或 `File` 并设置 `POSIX_SPAWN_SETPGROUP` (`pgroup = 0`)。
   - 指定 `cwd` 时走严格 POSIX-2008 的 `fork` + `O_CLOEXEC` 错误管道 + `setpgid(0, 0)` + 先打开重定向再 `chdir` + `execvp` (不依赖需 `_GNU_SOURCE` 与 glibc >= 2.29 的 `posix_spawn_file_actions_addchdir_np`), 保证相对 `File(path)` 按父进程工作目录解析且在任意 POSIX/clang `-std=c11 -Werror` 下可编译。
   - 合并父进程 `environ` 与 `env` 覆盖项后传给 `posix_spawnp`, 启动返回后立即释放全部临时 C 数组与字符串, 保证在成功与失败路径下 ASan/LSan 零泄漏。
   - 始终设置 `POSIX_SPAWN_SETPGROUP` (`pgroup = 0`), 使每个子进程成为独立进程组组长; `spawn_kill` 通过 `kill(-pid, SIGTERM)` 终结整个子进程组。
3. **异步信号安全转发**:
   - 另维护原子 PID 数组 `dawn_spawn_pids[DAWN_SPAWN_MAX]`, `SIGTERM`/`SIGINT`/`SIGHUP` 信号处理器以 lock-free 方式扫描所有活跃组长 PID 并执行 `kill(-pid, sig)` (与既有 `dawn_io_run` 共享信号转发逻辑), 防止父进程收到中断信号后留下满屏孤儿编译进程。
4. **`wait_any` 子集回收防状态丢失**:
   - 先对请求列表做一轮非阻塞检查 (已缓存 `exited` 或 `waitpid(pid, &st, WNOHANG) > 0`), 立即命中即回收返回。
   - 阻塞等待时调用 `waitpid(-1, &st, 0)`: 若收割到的子进程属于请求列表则直接标为已回收并返回 `(idx, encoded_status)`; 若属于进程表中另一个活跃槽位但不在本次请求子集内, 将其退出状态缓存到该槽位 (`exited = true; exit_encoded = encoded`, 原子清零 `dawn_spawn_pids[s]`) 并继续等待, 确保后续对该句柄调用 `wait_child` / `wait_any` 仍能精确取回状态而不出现 `ECHILD`。
   - 返回值采用紧凑单整型打包 `packed = (idx << 16) | ((encoded_status + 1024) & 0xFFFF)`, 避免在 C/JVM 运行时耦合元组的具体类布局。

### 5.2 JVM 与 `wasm32-wasi` 后端矩阵

| 后端 | 实现方式 | 已知平台边界 |
|---|---|---|
| **Native POSIX (Linux)** | `posix_spawnp` + `POSIX_SPAWN_SETPGROUP` + 世代槽位表 + `waitpid(-1)` 子集缓存 | 完整支持进程组 `kill(-pid, SIGTERM)`、`WIFEXITED` -> `Exited(code)` 与 `WIFSIGNALED` -> `Signaled(sig)` |
| **JVM (`dawn/rt/Io`)** | `ProcessBuilder` + 同步世代 `Process[]` 表 + `Process.onExit()` / `CompletableFuture.anyOf` + 关闭钩子 | JDK `Process.waitFor()` 在 POSIX 上将信号终止编码为 `128 + sig` (以 `Exited(128 + sig)` 返回), 且 `Process.destroy()` 面向子进程句柄而非 POSIX 进程组 `-pgid` |
| **`wasm32-wasi`** | 四个原语统一返回 `Err(ForeignError { kind = "io.unsupported_backend", ... })` | WASI 无子进程原语, 诚实拒绝并正确释放传入数组参数 |

## 6. 不做的 (理由)

- **不做 `Stdio::Pipe` 与流式子进程 stdin/stdout 管道**: 单线程下裸双向管道极易因 64 KiB 缓冲区写满而死锁, 需配套 `poll` 多路复用与非阻塞读写缓冲区, 留待真正出现流式子进程消费者时另立第二阶段设计。
- **不把 `with_child` 扩展成带 `timeout_ms` 或 `SIGKILL` 升级的看门狗**: 定时升级策略涉及平台计时与容忍窗口选择, 应由上层任务调度器按需组合 `clock_mono_ns` / `kill_child` 实现, 不在最小原语层硬编码策略。
- **不在本次改动中修改 `selfhost/src/nmain.dawn` 来消费 `effect Spawn`**: `selfhost/src` 受 `v0.107.0` 种子特性纪律约束, 必须等含本原语的 `v0.108.0` 发布并推进种子后, 再在独立 PR 中将 `nmain.dawn` 切至并行 `cc`。
- **不将 `selfhost/src/c/ctestrun.dawn` 的 `fork()` 测试池改写为 `Spawn`**: `fork()` 池依赖同镜像 Copy-on-Write 共享 `dawn_test_case` 函数指针表以实现零 `execve` 并发测试, 改用 `Spawn` 会引入不必要的子进程重载成本。
