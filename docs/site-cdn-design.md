# 站点整站走 CDN 的仓库侧前置：Playground 端点的构建期 origin

> 状态：**current**。2026-10-02 落地仓库侧（生成器、play-ui、两个脚本）；CDN、源站 vhost、
> DNS 的切换不在本仓库，由部署侧按第五节的清单做。
>
> 2026-12-14 更新：站点迁到 `dawnlang.org`，页面前面的缓存换成 Cloudflare（也缓存 HTML），
> Playground 可以部署在多台机器上。第一至七节按原日期保留，描述的是七牛时期的前提；
> 现行拓扑、五个端点、部署顺序与缓存清理见第八节。
> 2026-12-16 更新：前端多端点 `/api/health` 竞速选优与运行期故障切换见
> [play-multi-endpoint-design.md](play-multi-endpoint-design.md)。

## 一、问题

站点几乎全是静态页面，打算整域交给 CDN，HTML 与 `/assets/` 都从边缘出，源站只做回源。
挡路的只有 Playground：它在页面同源下用四个端点，`/api/run`、`/api/check`（POST）、
`/api/health`（GET），以及 `/api/lsp`（WebSocket 升级到 LSP 网关）。计划用的 CDN
不做 WebSocket 加速（厂商 FAQ 原话「暂不支持 websocket 加速」），而 WebSocket 在业界也普遍是
单独开关或单独产品，不是静态加速域名的默认能力。所以 `/api/lsp` 必须绕开 CDN。

只把 `/api/lsp` 拆出去不够干净：四个端点在源站是一组（同一套限流、同一台 runner、同一个
健康探测），拆一半等于源站要同时伺候两个 origin 的 `/api`。做法是四个一起搬到一个仍在
源站的独立 origin，页面留在 CDN 上。页面与 API 从此可能不同源，这就是本文的全部改动来由。

## 二、构建变量 `DAWN_SITE_PLAY_ORIGIN`

`site/build.sh` 导出它，默认空。生成器在 `site/src/main.dawn` 里读一次（`gen/pages.play_origin`，
与 `build_stamp`、首页数字同一条路：环境变量，不读文件，理由是 `scripts/site-dist-diff.sh`
在没有 `.git` 与 `selfhost/` 的快照里跑生成器，两条腿继承同一环境）。

- **空**：挂载点是 `<div id="dawn-playground" data-endpoint="/api/run"></div>`，与引入变量前
  逐字节相同。不设变量的构建产出的 `site/dist` 与改动前相同（第六节有证明）。
- **设置**：必须是裸 origin，`http(s)://` 加主机、可选端口，没有路径、没有尾斜杠，例如
  `https://play.example.test`。挂载点变成 `data-endpoint="<origin>/api/run"`。
- **不合法**：带路径、带尾斜杠、没有 scheme、或主机里出现字母数字与 `.-:` 以外的字符，
  构建直接 panic（`gen/pages.play_endpoint`）。字符集收窄也顺带保证这个值不需要转义就能
  进属性。

只有一个属性。前端从 run 的 URL 推出另外三个（第三节），生成器若写四个属性，四个就可能互相
不一致；一个属性不会。

链接检查（`gen/links`）不读 `data-endpoint`：`/api/run` 本来就不是生成器写出的文件，
绝对 URL 更不是站内链接。`gen/links.dawn` 里有一条测试把这件事钉住。

## 三、前端（`site/play-ui`）

`src/endpoints.ts` 的 `playEndpoints(run, location.href)` 把四个 URL 一次推好：
把末尾的 `/run` 换成 `/check`、`/health`、`/lsp`，再对页面地址解析成绝对 URL；LSP 那个
把 `http:` 换成 `ws:`、`https:` 换成 `wss:`（沿用 `lsp.ts` 的 `lspWebSocketUrl`）。
所以相对端点时三个兄弟落在页面 origin，绝对端点时全部落在 API 的 origin，任何地方都不
拿 `location.origin` 去拼。

挂载点没有 `data-endpoint` 时直接抛错，bundle 里不再留 `/api/run` 这个默认值：端点是页面
说了算，bundle 里的第二份默认值只会在某天与生成器分叉。不以 `/run` 结尾的端点同样抛错
（以前是静默不替换，check 会打到 run 上）。

跨域请求不用改写法：`fetch` 默认 `mode: 'cors'`、`credentials: 'same-origin'`，跨域时不带
cookie，也不需要带。`POST` 带 `Content-Type: application/json`，不是 CORS 的简单请求，浏览器
会先发 `OPTIONS` 预检。`GET /api/health` 是简单请求，不预检，但响应同样要带
`Access-Control-Allow-Origin`，否则版本号读不到（页面照常可用，只是工具栏不显示版本）。
WebSocket 不受 CORS 约束，浏览器自动带页面的 `Origin`，网关逐字核对 `PLAY_LSP_ORIGINS`
的逻辑不用改：页面 origin 仍是站点地址，没有变。

bundle 增量：`playground.js` 原始 +262 B，gzip -9 +91 B（143,680 → 143,771 B）。

## 四、脚本

- `scripts/play-live-check.py`：新增 `PLAY_API_URL`（`/api` 的基址，不含 `/run`）。不设时等于
  `PLAY_BASE_URL` 加 `/api`，即同源部署，行为不变；设了以后 runner 检查打到 API 的 origin，
  静态页检查仍在 `PLAY_BASE_URL`。
- `playground/deploy/redeploy.sh`：末尾提示的健康 URL 读 `PLAY_HEALTH_URL`，默认仍是
  `https://dawn-lang.dawnop.com/api/health`。

两个默认值都不在本次改动里变；切换那天由部署侧设置变量或改默认值。

2026-10-02 切换后已改默认值：`play-live-check.py` 的 runner 检查默认打
`https://play.dawnop.com/api`（不再由 `PLAY_BASE_URL` 推出），`redeploy.sh` 的提示默认
`https://play.dawnop.com/api/health`。`site/redeploy.sh` 在 rsync 之后经同一个 ssh 目标调用
部署机上的刷新脚本清 HTML 缓存（凭据不离开那台机器），`SITE_CDN_PURGE=0` 跳过，失败只告警。
（2026-12-14 起不再如此：缓存类型由 `DAWN_SITE_CDN` 显式选择，清理或回读失败即非零退出，
`SITE_CDN_PURGE` 已删除，见第八节。）

## 五、源站要满足的契约

本节只写仓库代码依赖的行为，不写具体的 vhost、域名、证书与地址，那些在私有部署仓库。

1. API origin 承接 `/api/run`、`/api/check`、`/api/health`、`/api/lsp` 四个路径，映射与今天
   站点 vhost 下的 `/api/` 相同（runner 的 `/run`、`/check`、`/health`，网关的 WebSocket）。
   限流照搬。
2. `run`、`check`、`health` 的响应带 `Access-Control-Allow-Origin: https://dawn-lang.dawnop.com`
   （逐字，不用 `*`；有 `Vary: Origin` 更稳）。429、413 等错误响应也要带，否则前端读不到
   状态码，只会看到网络错误（nginx 的 `add_header` 要加 `always`）。
3. `OPTIONS` 预检回 204，带 `Access-Control-Allow-Origin`（同上）、
   `Access-Control-Allow-Methods: POST, GET, OPTIONS`、`Access-Control-Allow-Headers: Content-Type`，
   可加 `Access-Control-Max-Age` 减少预检次数。不需要 `Allow-Credentials`。
4. `/api/lsp` 不加 CORS 头，网关的 Origin 白名单保持站点地址。
5. 站点 vhost 变成 CDN 的回源块后不再有 `/api/`。

构建时以 `DAWN_SITE_PLAY_ORIGIN=<API origin> ./site/build.sh` 出产物，再部署。顺序上先让
API origin 上线并通过 `PLAY_API_URL=<API origin>/api scripts/play-live-check.py`，再发布带绝对
端点的页面，最后切 DNS；回滚时页面用空变量重建即可回到同源。

2026-10-08 补：生产部署漏设该变量一次（页面调同源 `/api/health`，CDN 回 404），而
`play-live-check` 当时 25/25 仍绿，因为它只测 API origin 本身、不看页面指向哪里。现在
`site/redeploy.sh` 在变量为空或不是 origin 时拒绝部署，并核对构建出的两份 playground 页携带它；
`play-live-check` 新增「页面所指」一组检查：取线上 playground 页，读 `data-endpoint`，断言是
`PLAY_EXPECT_ORIGIN`（默认 `https://play.dawnop.com`），且该 origin 的 `/api/health` 为 200 并对站点 origin 带 CORS。
另外 `site/redeploy.sh` 要求 `DAWN_DEPLOY_COMMIT=<40 位 sha>`，脚本所在检出的 HEAD 不等于它、或已跟踪文件有改动时在构建前拒绝（同日另一次事故：`cd` 进已删除的工作树失败，脚本在错误检出上跑并发布了错误提交）。
`--page-file` 可对保存的页面离线复现（事故页红、正确页绿）。

## 六、验证（2026-10-02）

- 生成器差分：`origin/main` 的生成器与本次的生成器，在同一份快照数据、同一个 bundle、
  变量为空时写出的 `site/dist` 逐字节相同（`diff -r` 无输出）。设为 `https://play.example.test`
  时只有 `playground.html` 与 `zh/playground.html` 的挂载点一行不同，链接检查照常通过。
- 尾斜杠的 origin 让构建以 `not an origin` 失败；把校验改成恒真的变异体让
  `a play origin makes the endpoint absolute` 变红。
- 浏览器端：两种产物各在本机伺服，向本机 runner 发 Run 都拿到输出；绝对端点下 run、check、
  health 的请求与 LSP 的 WebSocket 都发往 API 的 origin（本机用一个带 CORS 头的小代理模拟
  第五节的源站行为），run 与 check 各先有一次 `OPTIONS` 预检。负控：同一代理去掉 CORS 头，
  Run 报 `Could not reach the run service`，控制台是三条 CORS 拦截，第五节的头确实是必需的。
- `PLAY_BASE_URL` 指本机静态站、`PLAY_API_URL` 指本机 CORS 代理跑 `play-live-check.py`：
  24 项全过，runner 的请求全部落在代理上。
- `scripts/site-dist-diff.sh` 在变量为空与设置两种环境下各跑一次，JVM 与 native 的 158 个
  产物均逐字节相同。

## 七、不做的（理由）

- **不把 API 的域名写进仓库。** 默认值保持现状，新 origin 只在构建与部署时以变量给出；
  仓库里除站点公开地址外不出现任何部署域名、IP 或登录名，部署细节归私有部署仓库。
  （2026-10-02 修订：切换后 `play.dawnop.com` 已是公开的 API 地址，监控与提示的默认值
  直接写它；IP、登录名与 CDN 凭据仍不进仓库。）
- **不给 check、health、lsp 各开一个属性。** 理由见第二节，一个属性不会自相矛盾。
- **不在前端加运行期的 origin 配置**（例如读 `<meta>` 或全局变量）。端点是构建产物的一部分，
  `site-dist-diff` 两条腿看到的是同一个值；运行期配置会让同一份 dist 在不同地方行为不同。
- **不让 CDN 代理 `/api/run` 与 `/api/check`。** CDN 支持 POST 回源，但 `/api/lsp` 反正要走
  另一个 origin，同一组端点分两处会让限流、健康探测与回滚各多一种情形。
- **不改网关的 Origin 校验。** 页面 origin 没变，白名单不需要变。

## 八、2026-12-14：Cloudflare 缓存与多机 Playground

### 8.1 现行拓扑

- 页面：`dawnlang.org` 经 Cloudflare 代理，HTML 与 `/assets/` 都可能在边缘缓存。
  HTML 浏览器侧 `max-age=0`，边缘 TTL 只是兜底；新内容靠部署时清理生效。指纹资产
  （`assets/<名>.<8 位 hex>.<扩展名>`）的名字随字节变，永不需要清理。
- Playground：五个端点，都由页面上唯一的 `data-endpoint`（`<origin>/api/run`）推出：
  `/api/health`（GET）、`/api/run`、`/api/check`、`/api/compile`（POST）与 `/api/lsp`
  （WebSocket）。第一节写的「四个」是 `/api/compile` 加入之前的数字。
- API 的公开 origin 有两种合法取值：独立的 API 主机（例如 `play.<站点主机>`，跨域，需要第五节
  的 CORS 契约），或站点 origin 本身（源站在站点主机上应答 `/api`，同源，不需要 CORS）。
  后者仍写成绝对地址 `DAWN_SITE_PLAY_ORIGIN=https://<站点主机>`，所以 `site/redeploy.sh`
  拒绝空值的保护不必放宽。WebSocket 能否经 Cloudflare 代理、源站 vhost 怎样分流，属于部署侧，
  不在本仓库。
- 同一个公开 origin 背后可以有不止一台 runner 机器。仓库里不写任何主机名、IP、zone 或凭据。

### 8.2 三个设置分开

两个部署脚本以前从站点 origin 机械推出 ssh 目标（`play.<站点主机>`）。现在拆成三个各自给出的值：

| 设置 | 含义 | 来源 |
| --- | --- | --- |
| `DEPLOY_HOST` | ssh 目标 | 调用者给出，无默认；等于站点主机时拒绝（那个名字解析到 CDN，不通 ssh） |
| `DAWN_SITE_ORIGIN` | 页面的公开 origin | 环境变量优先，其次 `scripts/repo.env` |
| `DAWN_SITE_PLAY_ORIGIN` | 页面写入的 API origin | 站点部署必填；Playground 部署只用于收尾提示，默认 `https://play.<站点主机>` |

`playground/deploy/redeploy.sh` 以前直接 `source scripts/repo.env`，会覆盖调用者设的
`DAWN_SITE_ORIGIN`；现在与站点脚本一样在子 shell 里读文件，环境变量优先。双机部署就是同一提交
换 `DEPLOY_HOST` 各跑一次，不改代码。

### 8.3 部署顺序

`site/redeploy.sh` 不再用一次 `rsync --delete`。那一步在替换页面的同时删掉上一版的指纹资产，
已经打开的旧页面（或边缘还缓存着的旧页面）再动态加载时得到 404。现在的顺序：

1. 构建前：核对 `DAWN_SITE_CDN`（`cloudflare` / `qiniu` / `none`，无默认）；`cloudflare`
   时核对 `DAWN_CF_ZONE_ID`（32 位小写 hex）与 `DAWN_CF_TOKEN_FILE`（属主是部署用户、权限不宽于
   600、不是符号链接、只有一个 token）；`qiniu` 时核对服务器上有刷新脚本。
2. 留回滚副本（不变）。
3. 读服务器上现有文件清单与上一版留下的 `.dawn-manifest`。
4. `scripts/site-cdn.py plan` 算出四份清单：新指纹资产、其余文件（页面、非指纹别名、
   `.dawn-version`、新的 `.dawn-manifest`）、待删文件、待清理 URL。
5. 先传新指纹资产，再传其余文件。rsync 每个文件先写临时名再改名，单个页面不会半截。
6. 删除本版不再带的文件，但上一版 manifest 里的指纹资产保留到下一次部署。服务器上没有
   manifest 时（第一次）一个指纹资产都不删。
7. 清理缓存，再回读公开页面。任一失败即非零退出，提示文件已在源站上线、但发布未验收，
   不打印 `=== done ===`。

清理的 URL 是新旧两棵树里所有非指纹文件的并集，外加每个 `index.html` 的目录形式
（`/`、`/zh/`、`/tutorial/` 等），所以删掉的页面也会被清掉。按 Cloudflare 单文件清理每次
至多 100 个 URL 分批，每批要求 HTTP 200 且 `success: true`；429 按 `Retry-After` 等待
（上限 60 秒），其余都是失败。token 只从文件读进 Python 内存、只放在请求头里，不进命令行参数，
所有输出（含 Cloudflare 回来的错误文本）都把 token 与 zone id 替换掉。

回读不比较整页字节，因为边缘可能改写 HTML（例如邮件地址混淆）。要求的是：两种语言的首页与
Playground 页都带着本次构建写进去的全部指纹资产名，Playground 页带着
`data-endpoint="<API origin>/api/run"`，这些资产都能取到 200。最多重试 6 次、间隔 5 秒。

### 8.4 检查

`scripts/play-live-check.py` 的三个变量应成组设置：`PLAY_BASE_URL`（页面 origin）、
`PLAY_EXPECT_ORIGIN`（页面应调用的 API origin）、`PLAY_API_URL`（runner 检查的 `/api` 基址，
不设时等于 `PLAY_EXPECT_ORIGIN` 加 `/api`）。同源部署三者分别是 `https://<站点>`、
`https://<站点>`、`https://<站点>/api`。页面组在 API 与页面同源时不再要求 CORS 头
（同源请求不需要，也不该为过检查而放开跨域），跨域时仍要求逐字等于站点 origin；并新增
`/api/lsp` 的 WebSocket 握手：站点 Origin 必须拿到 101、正确的 `Sec-WebSocket-Accept` 与
`dawn-lsp-v1` 子协议，外来 Origin 必须被拒。

2026-12-15 补：Cloudflare 对 urllib 默认的 `Python-urllib/3.x` User-Agent 回 403，换成普通的
自定义名字即回 200（用 v0.107.0 对线上站点实测）。所以 `play-live-check.py` 的全部请求（含
WebSocket 握手）都带 `User-Agent: dawn-play-live-check`，`site-cdn.py` 的清理与回读都带
`dawn-site-deploy`；两者的自测在本机服务器上读出请求头，断言非空且不含 `Python-urllib`，
去掉设置的变异体都会转红。

离线覆盖：`scripts/site-cdn.py --self-test`（计划、分批、凭据负控、对本机模拟 API 的清理与
回读，含 `success=false`、403、非 JSON、第二批失败、429 与错误文本里带 token 的脱敏），
`play-live-check.py --self-test` 一并运行它，外加 CORS 规则与对本机模拟网关的握手负控；
`scripts/deploy-guards/run.sh` 驱动两个部署脚本的新拒绝分支，每个分支配一个去掉该保护的
变异体。2026-12-14 本机实测该门禁由 114 项 13 秒变为 154 项 23 秒。

### 8.5 不做的（理由）

- **不在部署脚本里改 Cloudflare 配置**（缓存规则、DNS、代理开关）。那是部署侧的状态，
  脚本只清理与回读；token 也只授 Cache Purge。
- **不用整主机清理作默认。** 它会让指纹资产全部冷启动；只在回滚或结构大变时由人手做。
- **不按时间保留旧指纹资产。** 资产的 mtime 是构建时间，不是失效时间；按「上一版 manifest」
  保留一代，判据确定、可测，发布频率下也足够长。
- **不默认 ssh 目标。** 由站点名推导曾指向 CDN 代理的名字；多机部署时任何默认都是错一半。
- **不为同源 API 生成相对端点。** 绝对的同源地址在浏览器里同样同源，空值保护照旧有效。
