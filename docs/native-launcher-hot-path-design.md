# 源码启动器热路径迁入 Dawn

> 状态：**proposed**。动码前的调研与方案，不是已交付功能；实施仍在 P4 完成之后。

## 1. 问题与边界

目标是源码仓库中 native 链的 `./bin/dawn --version` 热启动中位数 **≤0.1 s**。
这是后续验收目标，尚无 Dawn 版本的性能结果。本文只提出依赖、失效、故障和测量合同。
P4-0 切默认不等于 P4 发布完成，也不授权在观测窗口内实施本方案。

源码启动器在当前 checkout 上验证开发用 S→A→B generation，最后执行 B。
安装后的发行 ELF 执行已交付编译器，不运行这个源码 generation 校验流程。
不能把已安装 ELF 的直接启动时间、旧 Python 验 lock 时间或 B 的单独执行时间当成本目标。
显式 JAR 链继续按原合同选择；native 验证失败不得切到 JAR、旧 B 或历史 S。

现行合同见 [native-seed-cutover-design.md](native-seed-cutover-design.md) 的第 15.1、17 节。
以下源码调查基点为 `488b9209855b49bb37fb317c8df08a7755d5aae7`；历史性能基点另列。

## 2. 既有测量与当前调用图的对应

[P4-pre2b 的公开验收 #1003](https://github.com/dawnop/dawn-lang/pull/1003)
绑定 head `0de5cc6da4f03e8c31d5fefc254b499a40f2c43b`。
2026-11-26 同机、固定 PATH、Python、配对 S、clang18/GCC13、`CC_JOBS=1`，
空 native cache 后一次冷启动为 187.936320 s；接着五次无 hook 的真实热启动为
0.544442、0.551545、0.532752、0.552956、0.560098 s，中位数 **0.551545 s**。
这是当时源码启动器的历史证据，满足当时 ≤0.6 s 硬条件；不能宣称是当前基点复测。

同 head 的留存 `breakdown-summary.json` 是另外五次带外置 hook 的诊断启动，保留真实校验和 exec。
重叠区间按 B 摘要、元数据、receipt/plan、其余的优先顺序归属，各项独立取中位数：

| 诊断项 | 中位 ms | 当前源码中的工作 |
|---|---:|---|
| 解释器启动 | 10.324 | shell 进入 Python；用空进程基线估计 |
| import | 30.540 | `launcher` 及验证模块装载 |
| stat / 元数据 / 文件集合遍历 | 157.151 | `source_files`、`DigestCache.read/resolve/recheck`、目录与查询绑定 |
| B 读取及摘要 | 27.712 | `output_identity`、`verify_receipt` 等当前字节验证 |
| receipt / source plan | 68.026 | `verify`、`builder.verify_receipt/plan` |
| 其余 | 269.030 | 规范编码、清单、S/A/B 探针、等待与测量残差等 |
| 带 hook 总墙钟 | 567.963 | 仅诊断，不替换无 hook 的正式五次样本 |

“其余”内含缓存装载 39.740 ms、查询等待与查找 17.659 ms，不能再加一次。
这些中位数不能精确相加，也不能相减推导移植收益。
同批 cProfile 中 `load_hot` 一次累计 60.810 ms、`inventory_sha` 13 次累计 127.939 ms，
含父子调用和线程等待，与上述 stopwatch 口径不同。
只删除 Python 启动和 import 没有证明可以达到 0.1 s；必须测量整个验证器。
原始来源为该 head 的 `bench.json`、`breakdown-summary.json`、`functions.json`；本文不新增计时。
本机工具链已有独立漂移，不用新环境数字替换冻结测量。

现行调用关系如下；冷、热分叉的位置决定哪些工作可以迁移：

```text
bin/dawn -> native-seed-chain.py default / launch -> launcher.launch
  generation: build.lock 独占锁，等待者取得锁后重新取输入
    last-generation.json 提示 -> DigestCache.load_hot(stat-cache.json)
      索引摘要 + 完整 payload 字节摘要的双向链接
      chain-receipt 原始字节与 generation/committed 的链接 -> baseline
    select -> controls/lockchain；默认 S 或完整 paired override；撤销/配对/ELF
    Queries(binding) -> snapshot
      Git HEAD/live_paths -> builder.source_files(live=True) -> portable
      toolchain.prepare -> warm -> dependencies.unchanged
        目录 key / racy 时成员摘要；实际头文件 cache.read
        clang/driver/ld 查询；本次 ldd 解析 -> 文件摘要/查询绑定
        不可复用 -> 完整工具链捕获
      inputs.compilation -> expected -> generation key
    key 不存在 -> 无摘要代理的 snapshot -> builder.build(S->A->B)
      cc depfiles -> dependencies.capture -> chain-receipt
      重新取 controls/snapshot -> verify -> fsync/rename -> committed marker
    key 存在 -> verify(expected, files, tc, compilation, chain_data)
      builder.verify_receipt 与 source/seed/output 检查并行
      A/B ELF、S ELF、阶段身份、规范 receipt、B source plan
    Queries.recheck -> select 重读控制 -> HEAD/live_paths 重读
    DigestCache.recheck -> 必要时 save(完整缓存 + compact index)
    更新 generation 提示 -> launch 的查询输出或 exec B
```

源码入口：[launcher.py](../scripts/native_seed/launcher.py)、
[stat_cache.py](../scripts/native_seed/stat_cache.py)、
[dependencies.py](../scripts/native_seed/dependencies.py)、
[builder.py](../scripts/native_seed/builder.py)、
[toolchain.py](../scripts/native_seed/toolchain.py)、[probes.py](../scripts/native_seed/probes.py)。

`source_files(live=True)` 包含 Git 已跟踪、已暂存、未跟踪文件，并扫描项目源码、manifest/lock、std/runtime；
`portable` 转换后才计算编译闭包。generation 还绑定 commit、tree 和完整源码清单，
所以 compilation 相同不保证 generation 命中，单独修改文档也不能伪称 generation 恒定。

`dependencies.capture` 收集各阶段每个单元、runtime、build-info 的 `-MD -MF` 输出，
校验 depfile 数量与绝对路径，保存 depfile 集合摘要、实际外部头文件摘要和 include 搜索目录。
目录记录还覆盖可能遮蔽嵌套头文件的已存在中间目录。
热路径不重新遍历全部未使用头文件；目录变化或实际依赖变化使 `warm` 返回不可复用，进入完整捕获。

历史完整缓存 17,270 条、紧凑索引 8,141 条，实际外部头文件 175 个、遮蔽目录 12 个；
这些是 #1003 对应 generation 的规模，不是新实现可硬编码的清单。
`load_hot` 只解析索引，却仍读取并校验完整 payload 字节；它没有把完整缓存校验删除。
`Content` 代理只在开发快照传递摘要；需要解码时重新读字节并核摘要。

## 3. 方案选择与启动信任依赖

建议先评估**一次性 Dawn 程序**，达不到目标且分段证据指向可复用状态时，再评审常驻方案。
两者都必须执行第 4 节的同一合同，语言迁移不构成放宽验证的理由。

| 方面 | 一次性 Dawn 程序 | 常驻 Dawn 进程 |
|---|---|---|
| 请求状态 | 每次重建，读取现有 generation 缓存；memo 在退出时消失 | 可留解析结果，但每次请求都重新核验输入与控制 |
| 可能省去的工作 | Python 对象/规范编码/遍历成本，收益待测 | 还可能省装载与解析；stat、ELF、依赖解析检查仍在 |
| 新增依赖 | 原生验证器的构建、身份与最小启动引导 | 另需客户端、连接端点、协议版本、对端身份和进程生命周期 |
| 并发 | 沿用独占 build.lock，等待者重取快照 | 每仓库隔离，跨请求与冷构建仍共用同一锁，不能回复排队前的答案 |
| 故障 | 错误退出，内核释放锁；下次重新验证 | 连接中断、旧进程、半消息、崩溃、升级均须显式处理 |
| 交付 B | 同进程最终 exec，保留信号/退出码 | 客户端必须复核本次授权并自行 exec，不让服务代跑编译命令 |

原生验证器不能用“待授权的旧 B”编译或自证，否则源码损坏时会循环信任。
建议评估由后续**已资格化、按正常协议晋级的 S**提供源码启动验证入口，bootstrap 先按现行规则
验证控制、S 的当前 ELF 字节、版本和完整 build ID，再进入 Dawn 验证器。
当前历史 S 不提供这种入口；新入口依赖未来种子构建、资格、晋级，不能现在把命令接到它上面。
也不能用未验证路径、最近 generation 提示或同目录自带摘要作为验证器执行授权。

独立 Dawn 可执行文件是另一载体，但须先定义由受信 S 构建它的完整输入、配方、输出 receipt、
引导端验证及升级失效规则；不能增加一个未经验证的本地 helper 绕过种子链。
保留小型 Python 引导的过渡方案可以测量，但其启动、import、控制/S 校验必须计入端到端目标。
若最终要完全消除 Python，引导端的 lock/history/revoked 验证也要迁入受信载体，并独立对拍；
不能先 exec 一个尚未建立身份的程序，再让它证明自己可信。

移植前须核实 Dawn 的文件系统/进程能力是否能表达纳秒 stat、完整 mode/dev/inode、
nofollow、fstat、符号链接解析、目录枚举、flock、fsync、原子替换和 exec。
缺少的能力只在 P4 后另行审查最小 runtime/FFI 支持，不假定现有 API 已满足。
规范 JSON 的重复键/常量拒绝、UTF-8、整数精度、排序和清单长度前缀编码须逐字节对拍。

常驻方案必须另有版本化请求：绑定仓库真实位置及身份、客户端/服务代码身份、请求序号、
当前 HEAD/live 文件集合、链选择、override、CC 和环境；跨 checkout、配方、用户不得共享授权。
端点须验证所有权与对端身份，拒绝不完整、重复、过期或不匹配响应，设置有界连接/请求超时。
文件事件只能提示脏状态，队列溢出或丢失事件不能被解释为未变化。
缓存对象不能跨请求暴露可修改引用；服务升级或身份不符时丢弃全部内存状态。

服务不可用时可显式回到同合同的一次性验证器，并把回退计入测量；验证拒绝则本次失败。
客户端收到结果后还须在锁与本次快照有效期内完成第 4 节的交付前重验，防止响应到 exec 的竞态。
若必须让服务长期持锁、传文件描述符或增加客户端重验才能保证这一点，须先测其总成本。
因此本文没有批准 socket 协议、守护进程安装、自动重启或共享编译服务。

## 4. 必须保持的合同

| 边界 | Dawn 实现必须保持的行为 |
|---|---|
| 选择 | 默认 qualified lock/history/revoked 完整验证；三项 paired override 必须同时出现；撤销身份不可重入；native 不接受 `DAWN_SEED` |
| 快照 | 重新发现 live 文件、manifest 和缺失 lock 占位；portable 后闭包、执行位、工具链/recipe、commit/tree 和控制 frame 共同参与现有身份 |
| stat 代理 | 绝对 path 加 dev/inode/size/mtime_ns/ctime_ns/完整 mode 全等才可复用；写入时间前至少一秒内、未来时间或已标 racy 的条目必须读字节，不能靠等待变安全 |
| 竞态 | 哈希前后 fstat 与路径 stat 一致；拒绝非普通文件和源码 symlink 父目录；工具链链接解析留痕；交付前重核文件、父目录身份、链接和观察目录 |
| depfile | 保留转义/续行/绝对路径拒绝规则和完整 depfile 集合摘要；实际头文件摘要、搜索根与嵌套遮蔽目录仍验证；racy 目录重核成员摘要 |
| 工具链 | clang realpath/stat、driver 输入、GCC 程序/库树、ld、recipe、解析库/加载器配置与目录绑定；racy/变化重新探测；ldd 每次真实解析，不持久复用答案 |
| 索引 | 一个原子封套内的完整 payload、索引、自摘要和双向绑定；schema/generation/字段严格校验；缺索引、损坏、错配直接拒绝，不静默降级到旧格式 |
| receipt/ELF | committed marker、generation、chain receipt 规范字节和链接；source/seed 配对树、阶段输出、S/A/B 当前 ELF 字节与摘要；各阶段至少一次真实版本/full build ID 探测；B source plan 一致 |
| memo | 清单按完整规范字节复用，不能按地址、路径或首尾片段代替相等；receipt 仅在重新读取字节相同后复用；S/A/B 探针按阶段区分 |
| 提交 | 冷构建完整输入，无热缓存答案；锁内重取输入、核控制变化；文件只读、目录可清理；数据同步与目录 rename 后最后提交 marker，失败 staging 不参与选择 |
| 交付 | 查询模式只输出既有结果，日志走 stderr；普通调用 exec B 保留 argv/cwd/环境、信号和退出码；交付前重核控制、override、HEAD/live 集合、query/stat 观察值 |
| 资格/发布 | 开发缓存、快照和 memo 不授权资格或发布；独立资格、release、冷构建仍全量读取，不消费热路径索引/查询缓存 |

合法输入变化意味着旧 generation 不可复用，按当前流程完整捕获或构建；
验证中途变化、缺 marker、损坏 receipt/索引或控制错误意味着拒绝本次调用。
二者不能都归类为“缓存 miss”后偷偷执行旧编译器；错误类别和 stderr 应能定位失败边界。
任何新缓存格式迁移都须另审，不能把自动修复写成吞掉完整性错误。

## 5. 保留的负控与后续验收

以下先证明旧检查会拒绝，再逐项禁用新检查确认测试会红；正控须证明恢复后能执行。

| 控制 | 必须观察到的结果 |
|---|---|
| 改字节、等长、恢复旧 mtime | ctime/摘要使旧答案不可用；不能执行旧 B |
| 换 inode 或仅改 ctime/mode，保留 size/mtime | 重验或拒绝；另测 dev、symlink 与父目录替换 |
| 同粒度改写、未来时间、racy 条目老化 | 仍读字节；验证期间替换文件必须拒绝 |
| 修改实际包含头文件 | 失效并完整捕获/重建 |
| 前置 include 根新增同名头文件或嵌套遮蔽目录 | 旧依赖集合即使字节未变也失效 |
| 只修改未使用头文件且不改变被监视目录 | 保持热命中；防止退回全树遍历 |
| 篡改索引，保留摘要 | 拒绝索引完整性错误 |
| 索引重算自身摘要，完整 payload 不变；反向也测 | 拒绝双向链接不一致 |
| 删除索引，保留合法完整 payload | 拒绝，显式清理后才可冷建 |
| 改 clang inode、GCC 树、recipe、动态库解析或加载器配置 | 重新探测，不能复用旧查询 |
| 新增未跟踪/暂存源或 lock；验证中改 HEAD/控制/override | 发现新集合或拒绝正在交付的快照 |
| 篡改 S/A/B、阶段文本、receipt/marker 或 source plan | 拒绝；S/A/B 同字节夹具仍各有真实身份探针 |
| 资格/release 装入禁止缓存读取的 spy | 正常全量路径通过，误接热缓存必红 |
| 并发冷请求、持锁者被杀、半提交 generation | 等待者重取输入；无 marker 不执行；普通清理无需 chmod |

常驻候选还需跨仓库/旧版本/过期响应、断连、超时、崩溃及事件丢失负控；
这些不替代上表，也不把正常验证失败当作重试成功。

P4 后先固定候选与 Python 基线、同机工具链/文件系统/缓存形态、PATH/CC/配对 S，
在没有身份变化的条件下交错测量。先各测一次空 generation cache 的冷启动，报告下载是否包含；
再各测五次真实热 `./bin/dawn --version`，逐次记录墙钟、退出码、stdout/stderr、
源码/控制/工具链与 B 身份，完整保留失败和样本顺序。热样本不得出现重编译。
无 hook 五次中位数 ≤0.1 s 才能声称目标达成；单次冷样本仅报告，不推断稳定回归。
分段、profile、syscall trace 另组运行，核零 Java、零 clang、无外网请求和规定的真实探针。
不得以 stamp/query、服务已连接后的处理时间或直接执行安装 ELF 替代端到端启动。
常驻候选分别报告服务冷启动、热请求、服务不可用回退与空 generation 冷建，不能混组取中位数。

建议落地顺序为：引导信任和系统能力验证；一次性 Dawn 验证器与 Python 的规范字节/拒绝对拍；
全套负控与真实热冷测量；只有证据支持时再评审常驻方案。
selector 接线、旧 Python 路径退役、缓存格式和新资格属于之后的实现 PR，不在本文交付内。

## 6. 冻结范围与不做的事（及原因）

本次仅新增本文和索引项。未来移植会涉及 selector（`bin/dawn`、`native-seed-chain.py`、`launcher.py`），
以及构建闭包内的 `stat_cache`、`dependencies`、`builder`、`contract`、`inputs`、`toolchain`、`probes`；
若入口进入 selfhost 或新增 runtime 原语，同样改变冻结编译输入，须在 P4 后按新身份重新安排资格。
不能因 `launcher.py` 在 compilation 闭包外就绕过窗口形态约束。

- 不实现 Dawn 启动器或常驻服务：P4 后债，当前观测窗口只接受前置设计。
- 不承诺移植即达 0.1 s：尚无候选实测；完整 ELF 读取、依赖解析和交付前重验仍有成本。
- 不删身份、stat、depfile、索引或负控来换速度：它们是执行授权与失效合同。
- 不改 compilation、窗口形态、job/steps、steps lock、准备策略、tile inputs 或 native 控制记录：冻结继续有效。
- 不新增 benchmark job、示例或 corpus：测量协议供解冻后使用，本次没有编译器实现需要接入门禁。
- 不扩展到安装 ELF、站点 prepare、发布协议或共享编译服务：各自有独立合同，不能借源码热启动提前推进。
