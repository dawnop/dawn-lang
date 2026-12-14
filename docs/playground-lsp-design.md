# Playground LSP 会话设计（#11）

> 状态：**current**。#11 当前变更集已经按本文落地「一个浏览器 buffer、一个隔离的
> native LSP 进程、一个有界会话」。gateway 采用第 5.1 节的标准库 Python 窄实现；代码合并
> 不等于生产上线。release 形态 `dawnc` 的资源数据仍须按第 7 节在 production-compatible
> Linux cgroup 中填写，用来复核当前保守限额，而不是阻止协议与隔离实现接受评审。

## 1. 今天缺的不是补全列表，而是一段有状态的语义会话

#11 开始时，Playground 有两套彼此不相认的工具：

- `site/play-ui/src/lint.ts` 在停止输入 1 秒后把完整 buffer POST 到 `/api/check`，再从
  CLI 文本报告里反解 range；429、5xx 或网络失败时保留旧诊断。
- `site/play-ui/src/dawn-lang.ts` 用正则扫描本文件声明，再拼上构建期生成的 builtin、
  关键字和少量构造子。它不知道 checker 已经解析出的类型和作用域。

所以变更前的 squiggle 是一次次独立编译，completion 是另一份近似语言。hover 不存在，
definition 也不存在。

真正的实现已经在 `selfhost/src/lsp/`：同一个 server 提供 diagnostics、completion、hover、
definition、document symbols 与 formatting；它以 stdio 上的 `Content-Length` frame 说
JSON-RPC，并在进程里保存 document / workspace / lifecycle 状态。对于 Playground 首版，
缺的是把这个**已有会话**安全地接到浏览器，而不是在 TypeScript 里重写第三个 checker。

## 2. 变更前部署给出的硬边界

本变更开始时，公开仓库能证明的生产形状如下；实际 443 nginx 配置在私有运维仓，本仓只能
提交 snippet 和部署说明，不能把「代码合并」写成「已经上线」。

| 边界 | 基线事实 | 来源 |
|---|---|---|
| HTTP broker | `dawn-play` 是长期 JVM 进程，监听 `127.0.0.1:8087` | `playground/deploy/dawn-play.service` |
| 公网入口 | 只有 `/api/run`、`/api/check`、`/api/health`；无 WebSocket location | `playground/deploy/nginx-play.conf` |
| 编译/运行并发 | `/run` 与 `/check` 共用 2 个 permit；check 最多等 2 秒，满载回 429 | `playground/src/main.dawn` |
| broker 上限 | `MemoryMax=1G`、`TasksMax=256` | `playground/deploy/dawn-play.service` |
| 一次性 sandbox | `MemoryMax=512M`、`CPUQuota=200%`、`TasksMax=64`、`RuntimeMaxSec=15` | `playground/sandbox/run-sandboxed.sh` |
| native 部署 | 基线 `redeploy.sh` 只送 launcher 与 selfhost JAR，不送 `dawnc` | `playground/deploy/redeploy.sh` |
| 输入 | runner 的 JSON body 最多 65536 bytes | `playground/src/main.dawn` |
| LSP 时序 | Full sync；server 端安静 150 ms 后分析；idle wait 不轮询 | `selfhost/src/lsp/server.dawn` |
| LSP wire 上限 | stdio frame header 8 KiB、body 64 MiB | `docs/lsp-framing-design.md` |

`run-sandboxed.sh` 的 15 秒 unit 是一次编译/运行的 backstop，不能原样拿来承载编辑会话。
反过来，LSP 自己的 64 MiB frame ceiling 是桌面编辑器协议的防失控上限，不是公开网页应当
接受的 source budget。gateway 必须在更外层维持 Playground 现有的小输入边界。

## 3. 首版的用户契约

首版只承诺一个 scratch buffer：

1. 诊断来自 LSP `publishDiagnostics`，不再把 CLI 文本反解成 range。
2. completion 先问 LSP，得到 checker 看见的本地声明、作用域、类型、构造子和 builtin。
3. hover 显示 LSP 的 Dawn 签名。
4. definition 只在当前 buffer 内移动光标和 selection。
5. Run 仍走现有 `/api/run`，分享链接仍只装一份 source；二者 wire contract 不变。

浏览器给文档一个固定的非文件 URI，例如
`untitled:dawn-playground/prog.dawn`。`uri_to_path` 对它返回 `None`，所以 server 走已有
standalone analysis：不发现项目、不读用户指定路径、不拉 Maven，也不会把另一个 session
的 workspace 纳进来。gateway 不接受第二个 document，也不接受客户端把 URI 换成 `file:`。

这条边界刻意意味着：首版不做多文件项目，不给 `use java` 提供 JVM classpath，definition
不跳进磁盘 std 或包。issue 要的是「definitions within the buffer」，这四项已经构成一个
可独立验收、不会偷偷长成云 IDE 的切片。

## 4. 进程模型：每个连接一个 native LSP

### 4.1 不共享一个 `run_lsp`

一个 shared server 看似省掉重复 std，但它的隔离代价比进程更大：

- `LspState` 的 lifecycle、document map、workspace map 与 standalone lease 都属于整个进程；
  一个 session 的 `shutdown` / `exit` 不是局部操作。
- request id、URI 和 server push notification 都没有 tenant 字段。multiplexer 必须重写并反向
  路由三者，任何漏写都会把 completion、diagnostic 或 buffer 内容送给另一位用户。
- server 会对 `file:` URI 做项目规划和 definition 文件读取。共享进程里，允许一个浏览器
  选择 URI 就等于允许它选择整个进程的文件世界。
- 当前 debounce 是一个进程内的单线程 read/analyse loop。某个昂贵 buffer 会挡住所有人的
  response；加租户队列等于另写 scheduler。

这些不是标准 LSP transport adapter 的工作，而是在复制 `LspState` 的所有权。首版拒绝这条路。
重开 shared model 的条件是 LSP server 自身先有显式、多租户且可行为测试的 session abstraction；
不能由网络层靠 URI 前缀假装隔离。

### 4.2 选择 native host

每个成功建立的浏览器连接独占一个 release 形态 `dawnc lsp` 子进程：

- 连接、stdio、LSP lifecycle 和 OS process lifetime 一一对应，不需要 request-id multiplexing。
- native host 已明确用 `jsig_refused_lease()`；首版正好不承诺 Java completion，也不需要在
  每个 session 里再养一个 JVM。
- binary 自带 embedded std，synthetic non-file URI 不要求给 session 暴露 checkout。
- kill process 就能完整回收 session；不需要相信一张共享 map 的每条清理路径都走到了。

这不是「native 一定更省内存」的性能断言。它只是功能边界更窄、没有 JVM classpath 的候选；
RSS、启动时间与诊断延迟仍须按第 7 节实测；过不了预算就停止上线这条方案，而不是把暂定
限额改口说成测量结论。

## 5. Transport：一条 WebSocket 只桥接一个 stdio

公网路径固定为 `wss://dawn-lang.dawnop.com/api/lsp`，开发环境仍用同源 `/api/lsp` 交给
Vite proxy。（2026-10-02 起站点走 CDN，公网路径改为 `wss://play.dawnop.com/api/lsp`，页面跨域
连接；页面 origin 仍是站点，所以网关的 Origin 校验不变，见 [site-cdn-design.md](site-cdn-design.md)。）浏览器与 gateway 之间用 WebSocket；WebSocket 的一条 text message 承载一个**不带
`Content-Length` 的 JSON-RPC body**。gateway 往子进程写时补标准 LSP frame，从子进程读时
按标准 frame 拆开再发一条 text message。首版只收 text message，关闭 `permessage-deflate`；
fragment 由所选 WebSocket 实现重组，完整 message 仍受同一个 byte cap。

gateway 自己拥有 lifecycle 边界：只接受 client adapter 固定的 initialize → initialized →
didOpen 顺序，socket 关闭时由 gateway 发 shutdown / exit。会话中其余 message 逐条验证：

- handshake 要求预定的 `Sec-WebSocket-Protocol`，并验证浏览器 `Origin` 等于站点 origin；这只挡
  drive-by browser abuse，不代替 IP rate limit 与全局 admission（非浏览器客户端能伪造 Origin）；
- 只放行 Full `didChange`、completion、hover 与 definition；不允许再次 initialize / didOpen；
- 所有 `textDocument.uri` 必须等于固定 synthetic URI；只允许一个 open document；
- 解 JSON 后再次检查 source UTF-8 byte length 不超过 Playground 现有 65536-byte budget；
- 单个 wire message 另设小而固定的 gateway 上限，不把 LSP 内层 64 MiB ceiling 暴露到公网；
- completion / hover / definition 在写入前先 flush 最新 Full sync。server 对任何 query 都会先
  flush 自己的 pending update，因此查询与所见文本同一顺序。
- 不在 allowlist 的 method 不关连接（2026-10-05 起）：通知（没有 `id`，含 `$/cancelRequest`、
  `$/setTrace` 这类 `$/` 开头的）静默丢弃；请求回 JSON-RPC 错误 `-32601 MethodNotFound`，`id`
  原样带回；两者都不进子进程、不改 lifecycle 状态。依据是 LSP 3.17「$ Notifications and
  Requests」一节（服务端不认识的 `$/` 通知可以忽略，`$/` 请求必须回 MethodNotFound）与
  JSON-RPC 2.0 §5.1 的错误码表。此前一律 1008 关连接，而通用 LSP 客户端（如
  `@codemirror/lsp-client`）请求一过时就发 `$/cancelRequest`，等于几秒内必断。`id` 照旧要是
  有界字符串或整数且不与在途请求重复，否则仍 1008；错误文案固定为规范原文，不回显 method。
  子进程没给 legend 时 `semanticTokens/range` 也按未放行处理，`full` 同样回 `-32601`。

### 5.1 已裁决：标准库 Python 的窄 gateway

当前 `packages/web` 建在 `com.sun.net.httpserver.HttpServer` 的完整 request/response 模型上，
没有公开 WebSocket upgrade、逐帧读写或 hijack seam。仓库也没有已固定版本、可直接复用的
server-side WebSocket dependency。为这个单一路由引入通用框架会增加供应链与常驻内存；把
WebSocket 顺手塞进 `packages/web` 则会同时扩大公共 API 和攻击面。

当前实现选择第三条、刻意更窄的路线：独立的 `playground/lsp_gateway.py` 只用部署环境已有的
Python 标准库，在 `127.0.0.1:8088`（配置也只接受数字 loopback）实现本协议所需的 RFC 6455
子集。nginx 是唯一公网入口，把同源 `/api/lsp` rewrite 到精确的 `/lsp`；gateway 不是通用
WebSocket server，也不进入 `packages/web`。

这条路线的安全边界写在代码和黑盒 contract 两处：

- upgrade 只接受精确 path、Origin allowlist、大小写敏感的 `dawn-lsp-v1` subprotocol 和版本 13；
  不接受 request body、extension 或握手后的预送字节；
- 只实现 masked text、bounded fragmentation、ping/pong 和 close；拒绝 binary，限制 header、
  frame 数、control frame 数、完整 message、消息速率与消息总数；
- upgrade 后 15 秒内必须完成到 `didOpen`，会话有 10 分钟 idle 和 30 分钟 absolute deadline；
  全局最多两个 native session，满载立即回 503 + `Retry-After`；
- JSON-RPC 在转发前重建 allowlist 字段，固定 URI、Full sync、lifecycle、pending request 数和
  64 KiB source；一个 WebSocket 只拥有一个 sandboxed native process；
- service 只监听 loopback；公网 rate/connection limit、TLS 和 Upgrade header 转发仍由 nginx
  负责。gateway 的 stdlib parser 不应被复用为任意 WebSocket 应用服务器。

HTTP create-session + polling 不作为推荐兜底：它需要并发 session registry、token、长轮询、
notification 队列和 GC，状态面比「socket 断开即回收子进程」更大。SSE 也只有 server→client
半条路，仍然要补另一条带 token 的 POST 通道。

## 6. 会话生命周期与 sandbox

gateway 只在 admission 成功后让 child **服务**一个连接。（2026-12-14 起，child 可以是
admission 之前就按同一条命令起好、尚未收到任何消息的一次性热实例，见第 12 节；
没有热实例时仍在这里冷启。）顺序固定：

1. 建立 WebSocket，创建一个 session id（只进日志，不成为客户端选择资源的凭证）。
2. 在专用 transient unit 中启动 `dawnc lsp`，接上 stdin/stdout/stderr。
3. gateway 验证并转发 client adapter 的固定 initialize / didOpen handshake；URI 在 gateway
   处固定，客户端只能提供 initial text。
4. socket close、protocol violation、child EOF、idle timeout 或 absolute timeout 任一发生，发送
   shutdown/exit 并关闭 child stdin，给一次短 grace；仍未退出就 stop 整个 unit。
5. 子进程完成正常退出或 transient unit stop 后才把 admission permit 放回。stderr 持续排空、
   只记录累计 byte count，不缓存或写入内容；进程 CPU、内存与 absolute lifetime 由 cgroup 兜底。

建议的产品策略是 **10 分钟无编辑/查询即 idle 回收，30 分钟 absolute 回收**。active 页面遇到
absolute 回收会自动新建 session、重新发送当前 buffer；这使泄漏或断线的最坏驻留时间有界，
也不把 session 做成需要持久化的资源。WebSocket ping/pong 只判死连接，不刷新「用户活动」。

LSP unit 与一次性 run unit 分开。它至少保持以下现有 hardening：`DynamicUser`、
`PrivateNetwork=yes`、`ProtectHome=yes`、`ProtectSystem=strict`、空 capability set、
`NoNewPrivileges=yes`、`MemorySwapMax=0`。它不需要 writable project dir，临时目录只用于
runtime 必需文件。LSP transient unit 使用 31 分钟 `RuntimeMaxSec` 兜住 30 分钟 session；当前
CPU、memory、tasks 与 parent slice 数值是第 7 节待实测复核的 hard ceiling，不能称为测量结果。

日志只记 session id、连接/子进程状态、stderr byte count、退出或拒绝原因；不记 source、hover
内容、method 值或完整 JSON-RPC body。公开 Playground 没有账户边界，日志不能反过来成为
一份代码仓库。

## 7. 合并/上线前补齐的 measurement 与 admission 复核

仓库现在有同一 release-native 形态在受限 WSL2 worker 上的开发证据；它回答「实现是否离谱」和
首版 admission 条件，但不冒充生产主机预算。当前仍用每 session 256 MiB、全局两个 session、
aggregate 512 MiB 的保守 hard ceiling；生产上线前须在实际 Linux cgroup 复测后再收紧。

用**将部署的同一个 release `dawnc`**，在 production-compatible Linux cgroup 中记录：

| 场景 | 记录 | v0.70.0 native / WSL2 cgroup，10 fresh process/例 |
|---|---|---|
| initialize 后空闲 | startup→initialize reply；idle RSS/PSS；60 秒 CPU time | initialize p50/p95/max 324.392/337.816/348.770 ms；60 秒 idle CPU 0 ms，RSS p95 29.22 MiB |
| 打开五个 Playground sample（各自 fresh process） | didOpen→diagnostics 的 p50 / max；peak RSS/PSS | 50 次全绿；diagnostics p50/p95/max 159.373/163.444/164.811 ms |
| 64 KiB 合法 source | didOpen→diagnostics；peak RSS/PSS | 10/10 全绿；201.751/207.550/207.550 ms；peak RSS p50/p95 34.26/34.38 MiB，PSS max 32.17 MiB |
| burst Full sync | one-in-flight 时 20 个本地 generation 只发 first/final；CPU time；peak RSS | 10/10 最终文本正确；总延迟 p50/p95 160.959/175.808 ms |
| completion / hover / local definition | response latency；答案正确性 | 10/10 正确；p50/p95 分别 3.723/4.830、0.345/0.431、0.301/0.461 ms |
| timeout / disconnect | unit 回收时间；permit 与进程数回到基线 | EOF 回收 10/10；p50/p95/max 33.031/33.518/33.518 ms；全部 100 次 cleanup max 66.793 ms |

原始 100 行在
[`playground/test/lsp-measurements/2026-08-30-win-wsl2.tsv`](../playground/test/lsp-measurements/2026-08-30-win-wsl2.tsv)：
binary 为 `dawnc 0.70.0 (native)`，harness commit `27945626`，cgroup v2 限制为 256 MiB、
swap 0、CPU 100%、pids 16。`playground/deploy/lsp-measure.py` 默认每例 10 个 fresh process，
逐行写且拒绝覆盖输出；`--self-test` 固定 65,536-byte source、framing/parser 与 TSV schema。

这份 WSL2 数据中，64 KiB peak RSS p95 加 25% 后向上取整为 43 MiB，sample p95 < 3 秒且
disconnect max < 2 秒，首版 stop 条件均未触发。但 WSL2 不是 production host，公开仓也不知道
生产 parent slice 的可用预算 `B`；所以它不授权把 256/512 MiB cap 改成 43/86 MiB，更不授权
上线。部署方仍须用同一脚本、同一 release binary 在实际 cgroup 重跑：

```sh
python3 -B playground/deploy/lsp-measure.py \
  --dawnc /opt/dawn/bin/dawnc --iterations 10 \
  --host-label production-cgroup --harness-commit <commit> \
  --output /new/path/lsp-measure.tsv
```

部署方先给 LSP parent slice 一个**不会挤掉现有 broker、两个 run sandbox 和同机服务**的总 memory
预算 `B`。取 64 KiB 场景的实测 peak RSS p95，加 25% headroom 向上取 MiB 为单 session
`MemoryMax = R`；全局 admission 为 `floor(B / R)`，同时受 tasks 和 CPU parent slice 的更小值
限制。`B` 必须来自生产运维预算，公开仓目前没有足够事实替维护者填写。

以下任一成立则方案停止、回到设计评审：

- 连两个 session 都无法在明确的 `B` 内同时存活；
- 64 KiB source 在 cap 内稳定 OOM；
- sample 的 didOpen→diagnostics p95 超过 3 秒；
- child disconnect 后不能在 2 秒内回收。

这四条是首版 admission test，不是上线后再观察的告警。

## 8. 慢与不可用时怎么降级

静态工具不是在 LSP 上线时删除，而是 fallback：

| 失败点 | 浏览器行为 |
|---|---|
| WebSocket handshake 429/503、网络失败 | 不建 session；diagnostics 继续用 `/api/check`，completion 用现有 static source |
| completion 超过 750 ms | 取消 UI 等待并立即给 static completion；不为此再启动一次编译 |
| hover / definition 超过 1 s | 本次显示 unavailable；编辑不被阻塞 |
| diagnostics 3 s 未到 | 关闭慢 session，下一次输入停顿回 `/api/check`；旧诊断在新结果前保留 |
| child / gateway 中途断开 | 保留当前 buffer 和最后诊断，带 jitter 重连一次；失败后保持 fallback。重连预算只在一条连接 ready 满 60 秒之后才回填，连上就断的 gateway 因此不会被反复重连 |

client 每次送 Full sync 时记本地 generation 与文本 snapshot。`publishDiagnostics` 到达时，只有
当前 editor 仍是那个 snapshot 才应用；否则丢掉旧结果，等待后续 sync。这不要求改现有 LSP
wire 去增加非标准字段。

LSP 恢复后，completion 合并时以 server 结果为先、按 label 去重；static source 始终可单独工作。
`/api/check` 至少保留一个发布周期，且 live check 同时验证 LSP 路径和 fallback 路径，之后是否
删除 compile-only diagnostics 另立决定。

## 9. 落地点与门禁

当前变更集的落点如下：

| 位置 | 改动 |
|---|---|
| `site/play-ui/src/lsp.ts` | WebSocket JSON-RPC client、UTF-16 position 转换、generation、request timeout 与 reconnect |
| `site/play-ui/src/main.ts` | LSP diagnostics/completion/hover/local-definition 接 CodeMirror；fallback 保留 |
| `site/play-ui/src/lint.ts` | 保留 `/api/check` parser，改成可切换 fallback，而非默认唯一来源 |
| `site/play-ui/vite.config.ts` | dev WebSocket proxy，行为与 production snippet 同源 |
| `site/play-ui/test/selftest.ts` | fake socket 的正常、慢响应、断线、重连、generation 与 UTF-16 range contract |
| `playground/lsp_gateway.py` | stdlib gateway、child framing、allowlist、admission 与 lifecycle |
| `playground/test/lsp_contract.py` | fake stdio LSP 驱动的黑盒 gateway contract |
| `playground/sandbox/` | 固定 native executable、session id 校验、transient unit hardening 与 sudoers |
| `playground/deploy/` | 新 service/slice、nginx WebSocket location、bounded real-native smoke、fresh-process measurement harness 与上线/回滚说明 |

`playground/test/lsp-contract.sh` 当前用逐帧 oracle 独立于 Dawn build 运行，结果为 **21 passed,
0 failed**，固定了：

- initialize → didOpen → diagnostics → completion → hover → local definition → shutdown；
- 两个并发 session 各有 child，同值 request id 不串线；
- source/message cap、第二 document、`file:` URI、binary frame 被拒绝；不在 allowlist 的通知被丢弃、
  请求回 `-32601` 且会话继续可用（2026-10-05 起，此前也是关连接）；
- Origin / subprotocol 不符时在 spawn 前拒绝，满 admission 回 503 + `Retry-After`；
- setup timeout、malformed child frame 与 active SIGTERM 都关闭 socket、回收 child/permit；
- deploy smoke 贯通 handshake→child→diagnostics，只对显式 503 有限重试，且每次有 30 秒不可续期
  monotonic deadline；日志断言确保 child stderr 内容不会落盘。
- service/slice、nginx route、sudoers、sandbox wrapper 与 native artifact 路径由静态 contract 读取，
  固定 loopback、cgroup hard ceiling、提权命令、隔离属性和相对 artifact 规范化。
- checked-in 100-row measurement 由 contract 固定场景/次数、v0.70 binary、cgroup、reap 与两条
  admission threshold，并拒绝 source/body/URI 列或私有 worker 路径。

contract 还会静态钉住 nginx、systemd、sudoers 与 wrapper 的关键联动；`nginx -t`、
`systemd-analyze verify`、`visudo -cf`、Python compile 与 shell syntax 是上线前静态检查。
production-compatible Linux 上的 real `dawnc` smoke 和第 7 节资源表仍是部署门禁，不拿 fake
oracle 冒充 native 性能证据。

现有 `scripts/selfhost-lsp-diff.sh` 继续守 server 的语义输出；bridge contract 守网络适配与隔离，
两者不能互相代替。若实现只新增 gateway/UI，不改变 selfhost LSP response，就不预写
`Emit-Change(lsp)`；门禁真测出 transcript 变化后再按仓库规则声明。

## 10. 一个 issue / 一个 PR，按逻辑 commit 分刀

#11 是 roadmap 上的一项功能，当前变更作为**一个 PR**评审，不再把可运行功能拆成四个相互等待
的 PR。创建提交时按以下逻辑 commit 保持 review 与 revert 边界：

1. **design**：本文与目录索引；
2. **gateway/sandbox/deploy/contract**：一 socket / 一 native child、framing/allowlist、admission、
   transient unit、nginx 与 fake stdio oracle；
3. **UI/fallback**：四项功能、generation/timeout、一次 jitter reconnect、`/api/check` 与 static
   completion fallback、Vite WebSocket proxy；
4. **measurement**：fresh-process harness、自测与受限 WSL2 的原始开发证据。

这些是一个 PR 内的 review slices，不授权生产发布。UI 在 endpoint 缺失时自动回现状；生产回滚
删除 `/api/lsp` location 并停止 gateway 即可，`/run` 与 `/check` 全程不迁移 wire contract。

## 11. 不做的（以及重开条件）

- **不做 shared LSP process**：第 4.1 节的 tenant ownership 没有 server-level abstraction。
  第 12 节的热池也不改变这一条：一个进程从生到死只服务一个连接。
- **不做项目/多文件**：需要可信的虚拟文件系统、package source 与跨文件 definition 策略；
  一个 buffer 的四项能力先证明 hosting 值得养。
- **不做 Java / Maven completion**：native host 明确拒绝，且公网页面不该为输入时的 query 拉包。
- **不在首版删除 `/api/check` 或 static completion**：它们是明确的退化路径。
- **不顺手给 `packages/web` 发明 WebSocket**：公共包协议与 RFC 6455 安全边界要自己的设计和门禁。
- **不把 compiler 放进浏览器 wasm**：当前 LSP 依赖 stdio、host IO 与 process lifecycle；改造成
  browser reactor 是另一条架构线。只有第 7 节证明 server-side 最小并发也不可部署时才重开。
- **不承诺 production 自动发布**：真实 nginx 443 配置不在公开仓库，deploy 是维护者手工步骤。

## 12. 一次性预热沙箱池与正常关闭的可观测性（2026-12-14）

### 12.1 问题与实测出处

2026-12-13 的生产复测（完整沙箱、release native `dawnc` 0.106.0、生产主机，n=3）给出：

| 测量 | 中位数 | 范围 |
|---|---|---|
| 完整沙箱冷启，创建到 initialize 响应 | 2063.492 ms | 2017.852 至 2193.731 ms |
| 同一完整沙箱，进程先启动 3 秒，initialize 请求到响应 | 0.949 ms | 0.758 至 1.249 ms |
| 直接 `dawnc lsp`，execve 到首次 stdin read（strace） | 1936.820 ms | 1881.977 至 2088.698 ms |
| 完整沙箱冷启的 cgroup `memory.current` | 约 90 MiB | 89.8 至 90.0 MiB |

约 1.9 秒花在 `dawnc lsp` 读第一条消息**之前**（加载并检查 embedded std、建 library），
不依赖任何会话输入。所以这段工作可以提前做，而不必等浏览器连上。同一次复测还发现：网关
解析了浏览器正常 close 帧的 code/reason 却没有记录，历史上 5 至 6 秒的短会话无法事后归因。

### 12.2 设计

**一次性热实例。** 网关在没有连接时按 `PLAY_LSP_WARM_POOL_SIZE` 预先起若干个与冷启**完全
相同**的子进程（同一个 `run-lsp-sandboxed.sh run <随机 id>`，同一套 transient unit 属性），
它们停在「尚未收到任何一个字节」的状态。连接被 admission 接纳后：

1. 同步地从池里取出最老的、仍存活的实例（取出与检查之间没有 `await`，单事件循环内天然
   互斥）；存活检查同时看 `returncode` 和 `/proc/<pid>/stat` 的 Z/X 状态，已死的实例丢弃并
   照常回收；
2. 池为空时透明回退冷启，行为与改动前逐字相同；
3. 会话结束时照旧 shutdown/exit 并 stop 整个 unit，**实例从不回池**；后台再异步补一个新实例。

取出的实例可能还在做 std 准备（池刚补上时），这时 initialize 只等剩下的那段，仍不慢于冷启；
日志里的 `warm_age_ms` 记录它被领取时已经活了多久。

**总量只算子进程。** 池与冷启共用一个子进程预算，等于 `PLAY_LSP_MAX_SESSIONS`：活跃会话的
子进程、池中实例、正在退役的实例三者之和永不超过它。补池只在有空余预算时发生；冷启在预算
被退役中的实例暂占时短暂等待（受 setup deadline 约束），而不是越过上限。生产值
`MAX_SESSIONS=2`、池 1：空闲时 1 个热实例（约 90 MiB），一个用户在线时 1 活跃加 1 热，两个
用户时 2 活跃、0 热。最坏情形仍是两个各 `MemoryMax=256M`、`TasksMax=16` 的 unit，正好落在
`dawn-play-lsp.slice` 的 `MemoryMax=512M`、`TasksMax=48` 之内，与改动前的最坏情形相同。

**寿命轮换。** `RuntimeMaxSec=31m` 从 unit 启动开始计时，不从领取开始。所以：

- 池中实例活到 `PLAY_LSP_WARM_MAX_AGE_SECONDS`（默认 600，硬上限 1200）就退役重热；
- 领取到年龄为 `a` 的实例的会话，其绝对期限取 `min(PLAY_LSP_LIFETIME_SECONDS, 1860 − 30 − a)`，
  到期以 1001 `session lifetime reached` 正常关闭，而不是被 systemd 在会话中途杀掉后报 1011。
  默认 600 秒时命中池的会话至少还有 1230 秒（20.5 分钟）；取硬上限 1200 时最少 630 秒。默认
  不取 1200 正是为了这条：轮换的代价是每 600 秒约 2 秒 CPU（约 0.33% 个 vCPU），远小于把命中
  会话的寿命砍到 10 分钟的代价。

**坏二进制不狂刷。** 池中实例在被领取前自行退出、或 spawn 本身失败，计一次失败，下一次补池
推迟 `1 s × 2^(n−1)`，上限 60 秒；一次成功领取或一次正常的年龄退役清零。冷启不受退避影响，
它本来就受 admission 约束。

**关停零残留。** 收到 SIGTERM 后先停止补池，再按原顺序取消并回收全部活跃会话，最后逐个 stop
池中实例并等待其退出。unit 侧的 `BindsTo=dawn-play-lsp.service` 与 `ExecStopPost` 的
`cleanup` 仍是兜底，因为热实例与会话 unit 用同一个前缀。

**关闭原因与阶段耗时。** `WebSocket.recv_text` 收到 close 帧时保存对端 code/reason（无载荷记
1005）。会话结束行追加：`pool_hit`、`acquire_ms`（领取或冷启子进程的耗时）、`warm_age_ms`、
`init_ms`（initialize 转发到响应）、`close_by=client|gateway`、`close_code`、`close_reason`。
reason 先把 `str.isprintable()` 为假的字符（C0/C1 控制符、换行、双向控制符等）换成 `?`，截断到
64 个字符，再以 JSON 字符串（ASCII 转义）落盘，所以无法伪造日志行或字段。仍然不记源码、
协议正文、Cookie 与认证头；close reason 是协议控制字段，不是用户文档。

### 12.3 安全边界不变的理由

- 进程与 sandbox 属性完全不变：热实例就是提前执行的同一条冷启命令，argv 固定，不含任何会话
  输入；systemd 侧的 DynamicUser、PrivateNetwork、seccomp、cgroup 限额照旧逐 unit 生效。
- 一个进程只服务一个连接：领取即出池，结束即销毁；没有「归还」这条代码路径。
- unit 名里的随机 id 在 spawn 时生成，与会话 id 分开记录；`stop` 仍只针对这一个 unit。

### 12.4 门禁

`playground/test/lsp_warm_pool_test.py`（由 `lsp-contract.sh` 运行）以带 1 秒「启动准备」的
fake LSP 黑盒驱动网关：命中池时 initialize 远快于冷启；连续三个连接拿到三个不同 PID，且每个
PID 在其会话结束后消失；池耗尽回退冷启且子进程总数不越预算；热实例死亡时透明冷启；超龄轮换出新
PID；坏子进程退避；SIGTERM 后活跃与热实例（含模拟 systemd unit 的同组 helper 进程）全部消失；
close code/reason 解析且控制符被清洗。六个变异体（关停不清池、会话结束把进程放回池、跳过超龄
轮换、退避归零、领取不查存活、判死后不 stop）必须各自以**自己的断言**让对应用例变红，脚本在同一
次运行里证明这点；因无关错误变红按失败处理。

### 12.5 不做的（理由）

- **不做多租户进程复用**：见第 4.1 节。处理过任何一位用户输入的进程不再服务第二位；热池
  只移动「与输入无关的 std 准备」，不改变隔离边界。
- **不在池里预发 initialize**：那样实例就不再是「从未收到任何消息」，而省下的只有约 1 ms。
- **不额外放宽 slice 或 `RuntimeMaxSec`**：预算靠「池与活跃共用一个上限」守住，不靠加资源。
- **不做 broker 或轻量沙箱替换**：每连接 sudo/systemd 开销约 88 ms，相对 2 秒不是主因
  （复测第 3.2 节），替换它要重新论证整套隔离。
- **不改 std 加载本身**：那是 selfhost 侧的另一条线，需要函数级剖析与资格验证；热池与它不冲突。
