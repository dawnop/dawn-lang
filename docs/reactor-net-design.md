# 原生非阻塞 `epoll` 反应堆与 `std/net` 协作式纤程网络设计

> 状态: implemented (Phase 1B, 基于 Phase 1A 用户态 `ctl` 纤程引擎)
> 日期: 2026-12-19

## 1. 背景与目标

Phase 1A (`docs/fiber-runtime-design.md`) 将 Linux `x86_64` 原生 `ctl` 一次性续延载体从每激活一条 `pthread` 替换为 16 指令用户态栈切换与惰性提交 `mmap` 保护页栈池, 实测 100,000 次 `ctl` 往返加速 `56.66x` (`233.6 ns/op`)、10,000 条并发续延仅占 2 个 OS 线程与 `49.8 MiB` VmRSS。

然而原生运行时仍缺少非阻塞多路复用与原生存活连接套接字原语, 服务端只能依赖一请求一进程 (`Accept=yes`) 方式运行, 无法支撑 HTTP/1.1 Keep-Alive、长连接聊天室推送或流式推理服务端。Phase 1B 在保持「单 OS 线程、0% 原子 RC 税、零 `async/await` 染色」红线的前提下, 补齐最小完整的底层 I/O 反应堆与纯 Dawn 代数效果网络层 (`std/net`)。

## 2. 架构分层与零染色边界

整体分为两层, 下层 C 运行时只提供薄系统调用封装, 上层 `std/net` 用普通 Dawn 代数效果 (`ctl effect`) 实现协作调度、定时器堆与资源必释:

1. **C 运行时薄原语 (`runtime/c/dawn_rt.{h,c}`, 严格位于 GPU 区间外)**:
   - 统一动态可扩容代际句柄表 (`dawn_net_slot`, 初始 256 槽、按需倍增至上限 65,536 槽), 句柄编码为 `(slot << 32) | gen` (保持正 63 位整数, `gen` 单调递增跳过 0), 彻底防御关闭后 ABA 误操作与伪造句柄 (`net.invalid_handle` / `net.closed`)。
   - **事件多路复用 (`epoll`)**:
     - `dawn_io_net_poll_create()`: `epoll_create1(EPOLL_CLOEXEC)`。
     - `dawn_io_net_poll_ctl(poll_h, op, target_h, events)`: 封装 `EPOLL_CTL_ADD/MOD/DEL`, 映射可读 (`1` -> `EPOLLIN | EPOLLRDHUP`) 与可写 (`2` -> `EPOLLOUT`) 关注集。
     - `dawn_io_net_poll_wait(poll_h, max_events, timeout_ms)`: 阻塞前调用 `dawn_slab_before_block()`, 正确处理 `EINTR`, 返回紧凑 `Array[Int]` (`[handle_0, revents_0, ...]`), 零临时对象封装。
   - **非阻塞套接字 (`SOCK_NONBLOCK | SOCK_CLOEXEC`, `MSG_NOSIGNAL` 防 `SIGPIPE`)**:
     - `dawn_io_net_tcp_listen(host, port, reuse_port)`: 支持 IPv4 / IPv6 与 `port == 0` 临时端口、`SO_REUSEADDR` 及可选 `SO_REUSEPORT`, `listen(..., 1024)`。
     - `dawn_io_net_tcp_local_port(listener_h)`: `getsockname` 读取实际绑定端口。
     - `dawn_io_net_tcp_connect(host, port)` 与 `dawn_io_net_unix_connect(path)`: 立即连通返回 `Ok(handle)`, `EINPROGRESS` 返回 `Ok(-handle)` (零额外堆分配), 由反应堆等待 `EPOLLOUT` 后调用 `dawn_io_net_connect_finish(handle)` 经 `getsockopt(SO_ERROR)` 完成握手。
     - `dawn_io_net_unix_listen(path)`: `AF_UNIX` 流式监听。
     - `dawn_io_net_accept(listener_h)`: 非阻塞 `accept4(..., SOCK_NONBLOCK | SOCK_CLOEXEC)` (TCP 连接自动设置 `TCP_NODELAY`), `EAGAIN` 返回 `Ok(0)`, 新连接返回 `Ok(stream_handle)`。
     - `dawn_io_net_read(stream_h, max_bytes)`: 非阻塞 `recv(..., MSG_DONTWAIT)`, `EAGAIN` 返回 `Ok(None)` (复用静态 `Option$None` 单例, 零堆分配), EOF 返回 `Ok(Some(empty_bytes))`, 有数据返回 `Ok(Some(bytes))`。
     - `dawn_io_net_write(stream_h, data, offset)`: 非阻塞 `send(..., MSG_NOSIGNAL | MSG_DONTWAIT)`, 支持偏移切片零拷贝续写, `EAGAIN` 返回 `Ok(-1)`。
     - `dawn_io_net_shutdown_write(stream_h)` 与 `dawn_io_net_close(handle)`: 半关闭写端与释放句柄槽/关闭 fd。
   - **跨平台与 JVM 边界**: `wasm32-wasi`、非 Linux 原生目标与 JVM 后端 (`dawn/rt/Io` 最小 stub) 统一诚实返回 `Err(ForeignError { kind = "io.unsupported_backend", ... })`, 不构造模拟层, 同时保持全仓 `intrinsic-parity.py` 100% 对齐。

2. **纯 Dawn 零染色效果层 (`std/net.dawn`)**:
   - **不透明代际类型**: `TcpListener`、`TcpStream`、`UnixListener`、`UnixStream`、`FiberId` (均继承 `Eq` / `Hash` / `Ord`)。
   - **三个正交代数效果**:
     - `pub ctl effect Fiber`: `fiber_spawn(body: fn() -> Unit !Fiber !Timer !Net) -> FiberId`、`fiber_yield() -> Unit`、`fiber_cancel(id: FiberId) -> Bool`。
     - `pub ctl effect Timer`: `sleep_ms(ms: Int) -> Unit`。
     - `pub ctl effect Net`: 非阻塞 `net_tcp_listen`、`net_tcp_local_port`、`net_tcp_accept`、`net_tcp_connect`、`net_unix_listen`、`net_unix_accept`、`net_unix_connect`、`net_read`、`net_write`、`net_shutdown_write`、`net_close_stream`、`net_close_listener`、`net_close_unix_stream`、`net_close_unix_listener`。
   - **高级便捷包装与结构化资源守卫**: `with_tcp_listener`、`with_tcp_stream`、`with_unix_listener`、`with_unix_stream` (均基于 `bracket`), 以及 `write_all`、`read_exact`、`with_timeout`。
   - **单线程反应堆处理器 `with_reactor`**:
     - `with_reactor` 在当前 OS 线程上创建一个 `epoll` 实例 (由 `bracket` 守护确保退出必关), 维护 FIFO `ready` 队列、按句柄索引的读写等待表 (`read_waiters` / `write_waiters`) 与基于 `io.clock_mono_ns()` 的定时等待集合。
     - **非阻塞快路径**: 每次 `accept`/`read`/`write` 均先直接尝试非阻塞系统调用; 若数据/缓冲立即可用, 零挂起直接返回结果; 仅在 `EAGAIN` 时才经 `ctl` 挂起当前纤程并按需向 `epoll` 注册读写关注。
     - **结构化取消与泄漏清零**: `fiber_cancel`、`with_timeout` 超时或 `with_reactor` 退出清理时, 对所有挂起纤程移除 `epoll`/定时器登记并调用 `discard(k)`, 自动触发纤程内所有 `bracket` 释放器关闭 fd, 保证 `dawn_ctl_live == 0` 且 0 fd 泄漏。

## 3. 实测性能与验证基线

测试环境: Linux x86_64 (Intel Xeon Platinum 8592+, Clang 18.1.3 `-O2`), 纯 Dawn 零 `async/await` 同步写法 (`std/net.with_reactor`), 3 次独立运行取中位数, 全程校验 `/proc/self/fd` 计数前后一致 (`fds_before == fds_after == 4`, 0 fd 泄漏)。

| 场景 | 并发规模与请求总量 | 耗时 (中位数) | 吞吐 (`req/s` / `conn/s`) | 延迟 (`P50` / `P99`) | OS 线程 / 峰值 `VmRSS` | FD 泄漏 |
| --- | --- | ---: | ---: | --- | --- | ---: |
| TCP Keep-Alive HTTP-like (同进程客户端+服务端) | `64` 并发连接 x `200` 请求 (`12,800` reqs) | `352 ms` | **`36,363 req/s`** (峰值 `39,751`) | `1,239 us` / `1,420 us` | `Threads: 2` / `3.9 MiB` | `0` (`4 -> 4`) |
| TCP Keep-Alive HTTP-like (同进程客户端+服务端) | `1,024` 并发连接 x `10` 请求 (`10,240` reqs, `2,048` 活跃纤程 + `2,048` TCP 套接字) | `1,248 ms` | **`8,205 req/s`** | `92.8 ms` / `104.7 ms` | `Threads: 2` / `17.3 MiB` | `0` (`4 -> 4`) |
| Unix Domain Socket 并发 Echo + `with_timeout` `discard(k)` 取消 | `512` 并发连接 + 超时取消 | `60 ms` | **`8,533 conn/s`** | N/A | `Threads: 2` | `0` (`4 -> 4`) |
| ASan + UBSan + LSan (`detect_leaks=1`) 并发压测 | `256` TCP 连接 (`1,280` reqs) + `128` Unix 连接 | `867 ms` / `69 ms` | `1,476 req/s` | `112.7 ms` / `128.1 ms` | `Threads: 2` / `38.6 MiB` | `0` (0 泄漏, 0 错误) |

说明: TCP Keep-Alive 场景中客户端与服务端全部运行于同一单 OS 线程内 (按单边服务端折算等效单核约 `75,000+ req/s`), 全部 2,048 条并发纤程与 2,048 个套接字总物理内存仅 `17.3 MiB`, 零原子 RC 税。

其他通过门禁: `gcc` 11.4.0 与 `clang` 18.1.3 `-std=c11 -O2 -Wall -Wextra -Werror` (普通与 ASan+UBSan) 零告警; `dawnc test --stdlib` (`298/298`) 与 JVM `dawn test --stdlib` (`298/298`) 全绿; `native-asan-tests.sh std` (`298/298`) 全绿; `dawn test selfhost` (`1,374/1,374`) 全绿; `ctl-live-contract` (7/7 基线 + 6/6 变异体) 全绿; `checker-corpus` (`254` 用例、`1,146` 诊断) 全绿; `intrinsic-parity.py`、`method-size-gate.py`、`gatemap.py --check`、`doc-check.py` 与 GPU 区间指纹 (`inputs.py HEAD == 84e6c491a8fe`) 全绿。

## 4. 不做的（理由）

1. **不做 `async`/`await` 语法与无栈状态机**: Dawn 已有用户态一次性 `ctl` 纤程与效果多态 `!e`, 同步写法即可在 `with_reactor` 下并发运行万级连接, 避免红蓝函数分裂。
2. **不在 JVM 后端堆砌 NIO `Selector` 模拟层**: 按去 Java 化长期裁决, 原生 OS 多路复用能力原生优先, JVM 侧统一以 `io.unsupported_backend` 最小 stub 诚实拒绝, 避免双栈维护税与 64 KB 方法上限负担。
3. **不在 Phase 1B 引入 `io_uring`、异步 DNS 线程池或 `SO_REUSEPORT` 多核线程调度**: `epoll` 在全部 Linux 与容器环境中零 seccomp 风险; 保持单 OS 线程不破坏 Perceus 非原子 RC 零税基石; 域名解析与多核 Share-Nothing Domain 留待后续阶段按需独立立项。
4. **不在 Phase 1B 改动 `packages/web` 既有协议层**: 本阶段先将底层反应堆与 `std/net` 夯实并经 1,000+ 并发与 ASan/LSan 压测验收, 后续再无包袱接入常驻 Keep-Alive HTTP 与流式推理服务。
