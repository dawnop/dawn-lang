# `packages/web` 原生 HTTP/1.1 Keep-Alive 反应堆服务器设计

> 状态: **current** (Phase 1B-2, 已实现, 基于 Phase 1B `std/net` `epoll` 反应堆与 Phase 1A 用户态 `ctl` 纤程)
> 日期: 2026-12-19

## 1. 背景与目标

Phase 1A (`docs/fiber-runtime-design.md`) 与 Phase 1B (`docs/reactor-net-design.md`) 已在 Linux `x86_64` 原生运行时落地轻量用户态 `ctl` 纤程与单线程非阻塞 `epoll` 反应堆 (`std/net`)。此前 `packages/web` 只有面向 `systemd Accept=yes` / `inetd` 的单请求交换模块 `web/exchange` (每请求一进程、响应恒定 `Connection: close`、逐字节读头避免超读), 尚未利用 `std/net` 支撑原生常驻 HTTP/1.1 长连接服务器。

Phase 1B-2 在 `packages/web` 新增 `web/reactor_server` (`packages/web/src/reactor_server.dawn`), 目标如下:

1. **零 `async/await` 染色复用既有业务代码**: 既有 `web/router` (`Route`、`route_get`、`guarded`、`body_limit`、`tagged`)、`web/middleware` (`Middleware`) 与 `web/types` (`Handler`、`Request`、`Response`、`ErrorFormat`、`BodySource`) 无需修改任何签名即可直接运行在原生反应堆之上。
2. **与 `web/exchange` 100% 语义一致**: 将 `web/exchange` 内部线协议解析与分帧辅助函数提升为包内可见 (`pub(pkg)`), 共享同一份 RFC 9110 请求头校验、路径点段拒收、预体 `Guard`、体上限与 `stream-body` 落盘、`Framing` 与 `HEAD`/`204`/`205`/`304` 语义, 不新增 `web/exchange` 公开符号, 既有 `web-exchange-contract` 零回归。
3. **完整 HTTP/1.1 Keep-Alive 与连接韧性**: 单连接多请求复用、块缓冲读避免逐字节系统调用、小响应头体合写规避 Nagle/Delayed-ACK 停顿、可配置 `ServerConfig` (`max_requests_per_conn`、`idle_timeout_ms`、`header_timeout_ms`、`max_connections`、`reuse_port`)、基于 `net.with_timeout` 与 `discard(k)` + `bracket` 的结构化超时取消与零 fd 泄漏、可停止的 `ServerHandle` 与可测试端口 `0` 入口。
4. **双后端编译与测试兼容**: `packages/web` 为纯 Dawn 跨后端包, 全部公开 API 与纯逻辑单测在 JVM 与 Native 双端编译通过; 涉及真实套接字的集成测试兼容 `std/net` 在 JVM 上诚实返回 `io.unsupported_backend` 的契约。

## 2. 架构设计

### 2.1 包内共享边界 (`pub(pkg)`)

`packages/web/src/exchange.dawn` 原有的 `Head`、`BodyKind`、`MAX_HEAD`、`MAX_CHUNK_LINE`、`MAX_TRAILER`、`READ_CHUNK`、`SPILL_CHUNK`、`parse_head`、`body_kind`、`chunk_size`、`bad`、`bad_body`、`bodyless_request`、`reason`、`hex_of`、`chunk_frame`、`drop_body_file`、`delete_quietly`、`append_piece` 改为 `pub(pkg)` 可见。

此改动不触碰 `scripts/web-exchange-contract/mutate.py` 的任何变异锚点, 也不扩大 `web/exchange` 的公开文档面。

### 2.2 块缓冲读取与 HTTP/1.1 Keep-Alive 状态机

每条连接持有一个值语义读缓冲 `ConnBuf { data: Bytes, off: Int }`:

1. **空闲超时 (`idle_timeout_ms`) 与读头超时 (`header_timeout_ms`) 分离**:
   - 当缓冲为空且等待下一笔请求首字节时, 通过 `net.with_timeout(cfg.idle_timeout_ms, ...)` 读取首个 8 KiB 块。若超时则返回空闲关闭 (依 RFC 9112 §9.8 静默关闭连接而不发 `408`); 若遇干净 EOF 或对端 RST 则静默退出并由 `bracket` 关闭 fd。
   - 一旦收到首字节 (或缓冲已有流水线续帧), 切换到 `header_timeout_ms` 截止窗口扫描 `\r\n\r\n`, 超过 `MAX_HEAD` 回 `431`, 超时回 `408`, 中途截断回 `400`, 全部强制 `Connection: close` 并断连以防 Slowloris 与走私失步。
2. **严格 RFC 9112 §9.3 Keep-Alive 判定 (`should_keep_alive`)**:
   - `HTTP/1.1` 默认保持连接, 除非请求头 `Connection` 含 `close` 令牌; `HTTP/1.0` 默认关闭, 仅当请求头 `Connection` 含 `keep-alive` 且不含 `close` 时保持。
   - 若处理器/中间件设置响应头 `Connection: close`、当前已达 `max_requests_per_conn`、请求在读完 body 前提前拒收 (`400`/`401`/`403`/`408`/`413`/`431`/`501`/`505`)、HTTP/1.0 无定长流式响应, 或流式响应发送发生截断/错误, 均强制回写 `Connection: close` 并在本笔后关闭连接。
3. **单次写帧快路径**:
   - 对 `Empty` 及 `<= 65536` 字节的 `Text` / `Binary` 响应, 将响应头与响应体合为单个 `Bytes` 一次性调用 `write_all` / `unix_write_all`, 减少一半系统调用并彻底避免未设 `TCP_NODELAY` 时的 Nagle/Delayed-ACK 40 ms 延迟悬崖。
   - 对大二进制体或 `Stream(source, length)` 响应, 先写响应头再分块写出, 流式源始终受 `bracket(..., close_source)` 保护, 无论正常结束、中途断连还是 panic 均保证精确关闭一次。

### 2.3 并发连接背压 (`max_connections`) 与优雅停止 (`ServerHandle`)

- **零惊群、零轮询连接槽位信号量**: 监听循环在启动时建立一对内部回环 TCP 令牌流 (`sem_r`, `sem_w`, 由 `bracket` 守护并在退出时关闭)。仅由单一监听纤程调用 `net_tcp_accept` / `net_unix_accept` (杜绝多纤程惊群); 每条连接纤程在退出 `bracket` 内先关闭客户端套接字再向 `sem_w` 写入 1 字节令牌。当 `in_flight >= cfg.max_connections` 时, 监听纤程阻塞于 `net_read(sem_r, 4096)`, 任意一条连接结束即由 `epoll` 微秒级唤醒并一次收割全部归还令牌。在不支持内部回环的假 `Net` 处理器单测中自动回退为按 `FiberId` 队列有序 `fiber_join` 限流。
- **结构化停止 (`start_tcp` / `start_unix` / `stop_server`)**: `start_tcp` 绑定套接字后立即查询 `net_tcp_local_port` 写入不透明 `ServerHandle` (支持传 `port = 0` 获取系统分配的临时端口), 派生监听纤程。`stop_server(handle)` 取消并 `fiber_join` 监听纤程, 并幂等关闭监听套接字句柄, 即使在启动后零纳秒内调用也不会泄漏监听 fd。

## 3. 实测验证与性能数据

在 Linux `x86_64` (Clang 18.1.3 `-O2`, 单进程服务端与客户端纤程共用单 OS 线程 `Threads: 2`, `ulimit -n 16384`, 每场景 3 轮取中位数, 全量校验 `verified_reqs == expected`, 真实路由 `/health` + `/users/{id}` JSON 序列化 + `/echo` POST 体 + 自定义中间件) 下实测结果如下:

| 场景 | 并发连接 / 请求数 | 中位数吞吐 (峰值) | P50 / P99 延迟 | OS 线程 | 峰值 VmRSS | 结束 fd 计数 |
|---|---|---|---|---|---|---|
| 64 并发 HTTP/1.1 Keep-Alive | 64 x 200 (12,800/12,800) | 13,867 req/s (13,928) | 4,426 us / 7,920 us | 2 | 9.6 MiB | 4 -> 4 |
| 512 并发 HTTP/1.1 Keep-Alive | 512 x 20 (10,240/10,240) | 6,489 req/s (6,623) | 72.8 ms / 90.7 ms | 2 | 23.9 MiB | 4 -> 4 |
| 1,024 并发 HTTP/1.1 Keep-Alive | 1,024 x 10 (10,240/10,240) | 4,394 req/s (5,084) | 205.1 ms / 225.9 ms | 2 | 23.4 MiB | 4 -> 4 |
| 韧性压测 (`max_connections=16`) | 32 中途断连 + 32 正常 + 16 空闲踢断 (`60 ms`) | 73 ms 完成 | 0 崩溃 / 0 泄漏 | 2 | 9.6 MiB | 4 -> 4 |

功能与内存安全门禁全绿:
- JVM `DAWN_SEED_CHAIN=jar ./bin/dawn test packages/web`: 117/117 通过 (`std/net` 在 JVM 诚实返回 `io.unsupported_backend`)。
- 原生无 Java `dawnc test packages/web`: 117/117 通过 (覆盖 Keep-Alive 复用、chunked 请求体、固定与分块流式 `BodySource`、`HEAD` 保活、`HTTP/1.0` 默认断连、`413`/`401`/`400` 点段早拒强制断连、`idle_timeout_ms` 静默踢断、Slowloris `header_timeout_ms` `408`、中途断连恢复、`max_connections = 2` 背压与 Unix 域套接字)。
- `scripts/native-asan-tests.sh --dawnc <dawnc> packages/web`: 117/117 通过 (ASan + UBSan + LSan 零泄漏零 UB)。
- `scripts/web-exchange-contract/run.sh`: 78/78 线协议 + 13/13 负控 + 256 MiB 流式上传全绿。
- `scripts/pub-doc-check.py`: 17 组公开文档转储 0 遗漏。

## 4. 不做的（理由）

- **不做 HTTP/2、TLS 终止与 HTTP/1.1 `Upgrade` (WebSocket)**: 生产入口由反向代理负责 TLS 与 H2 终结, 上游走本机 TCP/Unix HTTP/1.1 Keep-Alive; 避免把密码学与帧复用状态机塞进无依赖的 `packages/web` 核心包。
- **不做多线程 `SO_REUSEPORT` 调度器或跨线程共享连接表**: 保持 Phase 1A/1B 单 OS 线程 + 0% 原子 RC 税契约; 多核扩展由调用方在进程层按核启动多进程配 `reuse_port = true` 实现。
- **不做自动 `Date` 响应头与 `Expect: 100-continue` 握手**: 与既有 `web/exchange` 与反向代理分工保持一致, 不引入额外系统时钟格式化开销。
- **不修改 `web/exchange` 的公开 API 或 `Transport` 契约**: 保持 `web10` 100% 向后兼容, 既有 `Accept=yes` stdio 服务器与 `web-exchange-contract` 零受影响。
