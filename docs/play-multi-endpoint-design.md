# Playground 前端多端点竞速选优与故障切换

> 状态：**current**。2026-12-16 落地仓库侧（生成器、构建与部署脚本、前端纯逻辑路由模块与接线、离线自测与负控）；
> 节点专属域名、证书与 CORS/Origin 放行属部署侧前置，不在本仓库。

## 一、问题

站点迁至 `dawnlang.org` 并由 Cloudflare 代理静态页后，Playground 后端可部署在多个区域的独立节点上（见 [site-cdn-design.md](site-cdn-design.md) 第八节）。
仅靠分线路 DNS（例如 `play.dawnop.com`）存在两个局限：第一，解析只反映递归 DNS 出口位置，不等于浏览器真实链路的延迟；第二，单个节点出现网络中断、502/503/504 或 LSP 网关故障时，浏览器无法自动切到仍在服务的节点。

本设计在浏览器端增加多端点竞速选优与运行期自动故障切换，同时守住三条硬约束：

1. 不设多端点变量时，站点构建产物与原有单端点行为逐字节相同。
2. 整条路由（`/api/health`、`/api/run`、`/api/check`、`/api/compile`、`/api/lsp`）始终指向同一个节点，绝不混合路由。
3. 只对轻量的 `/api/health` 竞速，不对重资源的 `/api/lsp` 与 `/api/run` 竞速或做对冲请求。

## 二、配置协议与挂载点

### 2.1 构建变量

| 变量 | 含义 | 默认 |
| --- | --- | --- |
| `DAWN_SITE_PLAY_ORIGIN` | 主默认端点 origin，语义不变 | 空 |
| `DAWN_SITE_PLAY_ORIGINS` | 参与竞速的节点 origin，逗号分隔，每项必须是裸 origin | 空 |
| `DAWN_SITE_VERSION` | 页面构建版本，多端点时写入 `data-version` | `version.dawn` |

环境变量用逗号分隔以贴合 shell 习惯，HTML 属性用空格分隔以遵循 token 列表惯例（如 `class`、`rel`）。两种分隔符都不在合法主机字符集 `[A-Za-z0-9.:-]` 内，无歧义且无需转义。

生成器（`site/src/gen/pages.dawn`）校验规则：

1. `DAWN_SITE_PLAY_ORIGINS` 为空时，挂载点输出与原有 `play_mount` 逐字节一致。
2. `DAWN_SITE_PLAY_ORIGINS` 非空时，`DAWN_SITE_PLAY_ORIGIN` 必须非空；相对端点 `/api/run` 搭配多节点无意义，直接停建。
3. 每项去首尾空白后不得为空，并复用 `play_endpoint` 做裸 origin 校验；重复项报错而非静默去重。
4. 项数必须在 2 至 4 之间：1 项等于单端点应改用 `DAWN_SITE_PLAY_ORIGIN`，上限 4 保证竞速探针数量有界。
5. 主默认端点可以不在竞速列表中。典型部署里主默认端点保留分线路 DNS 名（作为无 JS 决策或全失败时的盲选落点），竞速列表填写钉死到单台的节点域名（如 `play-cn.dawnop.com` 与 `play.dawnlang.org`）。
6. `DAWN_SITE_VERSION` 写入属性前按 `[0-9A-Za-z.+-]` 校验；为空则省略 `data-version`（前端视为无版本偏好）。

### 2.2 挂载点形状

不设 `DAWN_SITE_PLAY_ORIGINS` 时（逐字节不变）：

```html
<div id="dawn-playground" data-endpoint="https://play.dawnop.com/api/run"></div>
```

设置 `DAWN_SITE_PLAY_ORIGINS` 时（单行，属性顺序固定为 `id`、`data-endpoint`、`data-endpoints`、`data-version`）：

```html
<div id="dawn-playground" data-endpoint="https://play.dawnop.com/api/run" data-endpoints="https://play-cn.dawnop.com/api/run https://play.dawnlang.org/api/run" data-version="0.107.0"></div>
```

保留 `data-endpoint` 且新属性只追加在末尾，保证旧版前端 bundle、`site/redeploy.sh` 既有 `grep -F` 与 `scripts/play-live-check.py` 的 `page_play_origin` 全部继续成立。列表项仍写 `/api/run`，沿用「每端点仅写 run URL，其余四端点由前端 `playEndpoints` 推导」的单一真相原则。

### 2.3 构建与检查脚本

- `site/build-env.sh` 导出 `DAWN_SITE_PLAY_ORIGINS`（默认空）。
- `site/redeploy.sh` 在 `DAWN_SITE_PLAY_ORIGINS` 非空时校验裸 origin、项数（2 至 4）与去重，并在构建后核对中英两页包含精确的 `data-endpoints="..."` 与 `data-version="<VERSION>"`；为空时行为不变。
- `scripts/play-live-check.py` 新增 `page_play_origins(html, page_url)` 与可选环境变量 `PLAY_EXPECT_ORIGINS`（逗号分隔）。设置后额外断言页面列表集合相等、每个节点的 `/api/health` 返回 200 且 `version` 等于树内 `VERSION`、跨域 CORS 放行站点 origin，以及所有节点的 `build` 摘要一致。`page_play_origin` 语义保持不变并增加防 `data-endpoints` 误匹配的自测。

## 三、竞速选优与缓存

### 3.1 参数与实测依据

| 名称 | 值 | 实测依据 |
| --- | --- | --- |
| `RACE_DEADLINE_MS` | 2500 | 2026-12-13 跨境新连接实测 TLS 就绪约 0.49 至 0.53 s、首请求 TTFB 约 0.8 s；2500 ms 留出两倍以上余量，同时避免最坏情况拖过 3 s |
| `MISMATCH_GRACE_MS` | 400 | 2026-12-13 双机分线实测跨境 RTT 约 253 ms、境内约 8 ms，差值约 250 ms 量级；400 ms 足以让版本匹配的远端节点在宽限内反超 |
| `ROUTE_TTL_MS` | 30 分钟 | 与单页使用周期匹配，且短于 LSP 网关 31 分钟会话上限 |
| `HOLD_DOWN_MS` | 5 分钟 | 被降级节点在抑制期内不参与选路 |
| `MAX_SWITCHES_PER_LOAD` | 2 | 两节点时最多 1 次有效切换，三至四节点时上限 2 次 |
| `MAX_ENDPOINTS` | 4 | 与生成器校验上限一致 |

### 3.2 选路流程

1. 读 `sessionStorage['dawn-play-route']`（记录 `{ origin, version, at }`）。仅当未过 `ROUTE_TTL_MS`、`origin` 属于当前列表、版本满足期望（无期望或精确等于页面 `data-version`）且该节点不在 `dawn-play-demoted` 抑制期内时命中缓存，直接采用而不竞速；同时向该缓存节点发一次 `/api/health` 供版本标签与活性复核，若复核遇到连接类故障即转入故障切换。
2. 未命中缓存时，候选集为列表去掉抑制期内的节点；若全部处于抑制期，则退回完整列表，不能因抑制导致无路可走。
3. 并行 `GET` 每个候选的 `/api/health`（`cache: 'no-store'`、`credentials: 'omit'`、带 `AbortSignal`）。这是无自定义头的简单 `GET` 请求，不触发 CORS 预检。
4. 仅接受 `status === 200`、JSON 可解析、`ok === true` 且 `version` 为非空字符串的应答；裸 `"ok"`、`ok: false`、非 JSON、非 200 一律视为该节点探针失败。
5. 判胜规则：无页面期望版本时首个被接受者立即胜出；有期望版本时首个版本匹配者立即胜出；仅出现版本不匹配者时记录最先到达者并启动 `400 ms` 宽限计时，等待版本匹配者。
6. 以下任一条件最早满足即结束竞速并 `abort` 其余在途探针：出现版本匹配胜者、所有探针均已落定、宽限到期、或 `2500 ms` 截止到期。
7. 结果优先级：版本匹配胜者 > 最快的不匹配者（标记 `skew`） > `data-endpoint` 主默认端点（标记 `unverified`）。同一 tick 平局按列表顺序打破。
8. 仅将「已验证且非 `skew`」的结果写入 `sessionStorage['dawn-play-route']`。`skew` 与 `unverified` 不写缓存，部署收敛后下次加载自然回到版本匹配节点。存储访问不可用或抛错时按无缓存降级，不阻断编辑器。

版本不匹配只降低优先级、从不拒绝服务，避免把部署顺序失误放大为全站不可用；也不做语义化版本「较新者优先」比较，因为在 CDN 缓存旧 HTML 与先发页面两种窗口里方向相反，只有与页面 `data-version` 精确匹配才能保证与侧栏样例一致。

### 3.3 竞速期间的交互衔接

选路暴露为单个 `Promise`（`route.ready`），各消费者在发请求时读取当前端点，而非在挂载时把 URL 拷成常量：

- **单端点页面（无 `data-endpoints`）**：不走异步 `startWhen`，直接沿用原有同步 `lsp.start(initialCode)` 时序与单次 `/api/health` 读取。
- **多端点页面**：
  - `DawnLspClient.startWhen(target, initialText)` 同步将状态置为 `connecting`，等待选路 `Promise` 兑现后再建立 WebSocket。这样 `dawnDiagnostics` 首次订阅收到的是 `connecting` 而非 `fallback`，不会在选路未定前向错误端点白发 `/api/check`。用户在选路期间的编辑正常进入 `lsp.update()`，建连后同步最新文本。
  - `Run` 先置 `running` 并显示 `Running…`，再 `await route.ready`，只向胜者发一次 `POST`。
  - `ComparePane` 的 `host.endpoint` 改为可同步或异步返回当前 compile URL，使 `?view=` 打开即编译与手动编译同样等待选路完成。
  - `dawnDiagnostics` 的 `endpoint` 参数改为取值函数 `() => string`，在 `checkWithHttp` 内取值；它只在选路完成后的 `fallback` 状态运行。
  - 版本标签直接复用竞速胜者的 `/api/health` 应答，不再多发一次重复请求。

## 四、运行期故障切换

### 4.1 故障分类

- **触发切换（连接类故障）**：
  - HTTP（`run`、`check`、`compile`、`health`）：`fetch` 抛出非 `AbortError` 的网络异常，或返回 `502`、`503`、`504`。
  - LSP：客户端自身允许的 1 次抖动重连也失败后的连接类放弃（握手超时、socket error/close、`initialize` 失败或超时、子协议未协商），通过内部原因分类的 `onGiveUp` 回调通知路由层。
- **不触发切换**：`429`（容量限流应答，切走等于绕过限流并转嫁压力）、`413`、`500`、正常编译错误或运行超时、LSP 诊断超时（`retry=false`）、LSP 协议错误（非文本、坏 JSON、非法 JSON-RPC）以及显式 `stop()`。

### 4.2 切换、重试与防乒乓

`route.fail()` 采用单飞（single-flight）语义：并发到达的 `Run` 失败与 LSP 放弃共享同一次故障竞速与切换。切换时：

1. 将当前节点写入 `sessionStorage['dawn-play-demoted']`，开启 5 分钟抑制期（跨页面刷新生效）。
2. 若本页切换次数已达 `MAX_SWITCHES_PER_LOAD`（2 次），或除去抑制节点与当前节点后无候选，或剩余候选无人通过 `/api/health` 校验，则不切换、留在当前节点。
3. 选出已验证的新胜者后更新当前路由与缓存（仅非 `skew` 写缓存），调用 `lsp.retarget(winner.lsp)`，并打印 `console.info('playground: switched to', origin)`。
4. `lsp.retarget(url)` 以 `retry=false` 放弃旧连接、更换目标 URL、重置重试计数与 `readyAt` 并发起新连接，同时保留当前编辑器文本与 `generation`。

各消费者行为：

- **Run**：首次遇到连接类故障且切换成功时，在新节点自动重试一次，此后不再重试。
- **手动 Compile**：同 Run，自动在新节点重试一次；编辑防抖触发的自动编译不重试，下一次自然走新节点。
- **HTTP 诊断兜底**：触发 `route.fail()` 但不立即重试，保持现有「保留上次波浪线」行为，下一次检查走新节点。
- **LSP**：`retarget` 后回到 `connecting -> ready` 自动取消 `/api/check` 兜底；若新节点 LSP 仍失败且无剩余候选，停留在 `fallback` 并把 `/api/check` 发往当前节点。两节点都「health 通、LSP 坏」时，每节点最多 2 个 socket，总共 4 个即停住。

### 4.3 与预热沙箱池的配合

`INITIALIZE_TIMEOUT_MS` 从 `3000 ms` 提高到 `6000 ms`。2026-12-13 LSP 性能实测显示：预热池热路径 `initialize` 仅约 `0.949 ms`，但池耗尽或轮换时退回冷启沙箱的中位数为 `2063 ms`，真实浏览器侧响应曾落在 `2840 ms`，叠加跨境 RTT 极易越过旧的 `3000 ms` 阈值并引发误切与池位级联耗尽。提高到 `6000 ms` 可覆盖冷启加跨境并留出余量，同时保持握手超时 `3000 ms` 与诊断超时 `3000 ms` 不变。

由于 `@codemirror/lsp-client` 的 `timeout` 作用于全部请求，提高到 `6000 ms` 后 `rename` 的有效上限从原先被截断的 `3000 ms` 变为其自身声明的 `4000 ms`，其余查询自带更短截止，不受影响。该行为由离线自测明确记录。

### 4.4 UI

不新增任何可见元素。仅在现有版本标签 `Dawn x.y.z` 的 `title` 后附加当前服务主机名：

- 版本一致或未指定页面版本：`The compiler release the run service uses (<host>)`。
- 版本不一致（skew）：`The compiler release the run service uses (<host>). This page was built for Dawn <pageVersion>`。

## 五、测试与负控

- 前端测试沿用现有 `esbuild` + `node` 自测体系，不引入新测试框架。`site/play-ui/src/route.ts` 注入 `fetch`、`clock` 与 `storage`，在关闭 `globalThis.fetch` 的离线环境下用手动假时钟覆盖 R1 至 R21 全部场景与单点变异体负控。
- 站点生成器侧在 `site/src/gen/pages.dawn` 增加多端点校验与输出测试，并由 `scripts/site-dist-diff.sh` 守护默认构建逐字节不变。
- `scripts/play-live-check.py --self-test` 覆盖 `page_play_origins` 解析、`data-endpoints` 不干扰 `page_play_origin` 以及多节点 `build` 不一致判红；`scripts/deploy-guards/run.sh` 覆盖 `site/redeploy.sh` 的多端点校验与变异体。

## 六、不做的（理由）

1. **服务端 GeoIP 改写 HTML**。同一 URL 输出多份 HTML 会破坏 Cloudflare 边缘缓存或导致跨区串页，且引入 IP 库维护成本；浏览器端实测真实链路更准确。
2. **跨区域混合路由**（HTTP 发 A、LSP 发 B）。版本短时不一致时会让诊断与运行来自不同编译器，且排障与限流边界翻倍。
3. **对 LSP WebSocket 竞速**。每个会话占用一个沙箱进程（约 90 MiB，冷启约 2 秒 CPU 或消耗一个预热池位），对落选节点开投机连接会浪费稀缺池位。
4. **对 `/run` 做对冲请求（hedging）**。会双倍占用并发许可并放大 `429`。
5. **在 `429` 上故障切换**。`429` 是正常容量保护，切走等于绕过限流并把压力整体转嫁到另一节点。
6. **语义化版本「较新者优先」**。在旧 HTML 缓存窗口与先发页面窗口中方向相反，只有与页面版本精确匹配才与样例一致。
7. **版本不匹配时拒绝服务**。会把部署顺序问题放大为全站不可用，拦截职责在 `play-live-check.py` 与部署顺序约束。
8. **后台周期复测与自动切回**。无后台定时器即可从根上杜绝半故障时的周期振荡，切回留给下次页面加载与抑制期过期。
9. **`localStorage` 持久化选路**。网络位置随标签页当前网络与代理变化，`sessionStorage` 30 分钟 TTL 足够避免页内重复竞速又不跨天钉错节点。
10. **新增可见区域徽标或状态栏**。保持工具栏克制，主机名放进版本标签 `title` 已足够排障。
11. **前端遥测上报选路结果**。不增加新的上报端点与隐私面，节点访问日志已能统计流量分布。
12. **网关独立健康端点或池水位探测**。需修改网关公网协议并暴露内部池状态，留待预热池上线收集真实耗尽数据后再评估。
13. **Service Worker 路由层**。引入额外缓存与生命周期复杂度，收益仅为搬迁同一份纯逻辑。
14. **Cloudflare Worker 按地区注入端点**。同样分裂边缘缓存，并把选路逻辑移出本仓离线测试范围。
