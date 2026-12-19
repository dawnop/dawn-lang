# docs/ 索引

> 状态：**current** —— 全目录的分层与生命周期索引。**每篇文档的权威生命周期在它自己的
> 文件头**；本索引只帮助定位材料，不登记设计任务进度。

`docs/` holds specifications, research, designs, progress reports,
retrospectives and operations. Historical claims may no longer describe the
implementation. This index groups the material and records document lifecycles;
`scripts/doc-check.py` verifies that every document is linked from it, and
prints how many there are on every run.

**文档生命周期取值**

| 生命周期 | 含义 |
|---|---|
| **normative** | 权威定义。实现与它冲突就是实现的 bug。只有一篇。 |
| **current** | 描述当前的架构或流程，可以照着做。 |
| **historical** | 当时的决策/调研/落地记录。**读作历史，不是现状**；结论可能已被后续推翻。 |
| **proposed** | 已写成方案、尚未评审通过。范围与决策点可读，**不要照着实现**。 |

---

| [java-class-metadata-design.md](java-class-metadata-design.md) | current | 已落地的受界 class reader、封闭上下文、八项 Jsig 数据宿主与显式 native doc；原字节资格、错误通道、预算归属及 JMOD/Maven 扩围边界。 |

| [site-native-inputs-design.md](site-native-inputs-design.md) | current | 已落地的 native/data 独立制备、工具与 bundle 收据、十四包 fresh staging；真实无 Java 冷暖消费、独立 JVM oracle 与收官核验。 |

| [api-snapshot-native-design.md](api-snapshot-native-design.md) | current | 发布快照按目标传入原始 class 数据，消费本版 native artifact；完整包清单、可靠拒绝与轻量发布接线合同。 |

| [branch-sibling-typing-design.md](branch-sibling-typing-design.md) | current | issue #1070 刀 1：`if`、staged `if`、`match` 与列表条件元素的统一分支定型规则、覆盖边界与不做的理由。 |

| [lambda-partial-expected-design.md](lambda-partial-expected-design.md) | current | issue #1094：泛型高阶函数回调内局部部分期望传播、`propagate_ret` 分离、严格闭合播种与防变量泄漏边界。 |

| [derive-product-design.md](derive-product-design.md) | current | 领域中立结构化积协议 `derive Product`（prelude `HNil`/`HCons`/`Product`）与放宽条件 `impl` 关联类型投影及终止性守卫。 |

## 权威规范

| 文档 | 生命周期 | 说明 |
|---|---|---|
| [spec.md](spec.md) | **normative** | 语言的权威定义（词法、类型、效果、comptime、互操作、编译模型）。 |
| [spec.en.md](spec.en.md) | **normative** | 上面那篇的**英文译本**。改规范先改中文，再改这里；两者不脱节由 `doc-check.py` 的 transl 检查盯着。 |

固定六参入口：[gpu-k3-entry6-design.md](gpu-k3-entry6-design.md)。

只读布局与有效前缀：[tile-read-layout-design.md](tile-read-layout-design.md)。

GPU 宿主尺寸上界：[gpu-host-overflow-design.md](gpu-host-overflow-design.md)。

scaled MMA 组合与架构拒绝覆盖：[gpu-n6-scaled-mma-design.md](gpu-n6-scaled-mma-design.md)。
E8M0 默认转换的源值合同与位适配：[gpu-g31-e8m0-design.md](gpu-g31-e8m0-design.md)。
Scaled MMA accumulator coverage: [gpu-g31-4-scaled-mma-acc-design.md](gpu-g31-4-scaled-mma-acc-design.md).

装配器版本身份严格拒绝：[gpu-assemble-version-design.md](gpu-assemble-version-design.md)。

声明式 GPU Autotuner 与双层内容寻址缓存：[gpu-tileauto-design.md](gpu-tileauto-design.md)。

效果来源提案（observe 机制，已拆除）：原设计归档为 [effect-provenance-design.md](history/effect-provenance-design.md)，拆除的理由与留下的东西见 [observe-removal.md](observe-removal.md)。

编译器代写调用记录：[call-records-design.md](call-records-design.md)，效果的 `calls` 子句与 Core 变换，与手写 marks 并存对拍；R4-f0 设计与 R4-f1 实现。

## 当前全仓审查（v2）

SAM 值边界修复方案：[sam-value-design.md](sam-value-design.md)。

Playground 补全生成入口：[play-ui-builtins-design.md](play-ui-builtins-design.md)。

原生 `ctl` 轻量用户态纤程运行时设计：[fiber-runtime-design.md](fiber-runtime-design.md)。

原生非阻塞 `epoll` 反应堆与 `std/net` 设计：[reactor-net-design.md](reactor-net-design.md)。

| 文档 | 生命周期 | 说明 |
|---|---|---|
| [codebase-audit-v2.md](codebase-audit-v2.md) | current | v0.60 冻结严重度与证据、机器权威的当前四状态分区、冻结 P1 映射和执行顺序。 |
| [codebase-audit-v2/00-methodology-and-retractions.md](codebase-audit-v2/00-methodology-and-retractions.md) | current | 基线、证据等级、严重度、历史快照与处置边界。 |
| [codebase-audit-v2/01-syntax-and-formatting.md](codebase-audit-v2/01-syntax-and-formatting.md) | current | lexer、parser、formatter、pattern 与编辑器语法。 |
| [codebase-audit-v2/02-types-effects-and-semantics.md](codebase-audit-v2/02-types-effects-and-semantics.md) | current | 类型、效果、Cursor/Char 与 nominal abstraction。 |
| [codebase-audit-v2/03-compiler-and-runtime-architecture.md](codebase-audit-v2/03-compiler-and-runtime-architecture.md) | current | checker、Core、comptime 与双后端架构。 |
| [codebase-audit-v2/04-cli-lsp-build-and-release.md](codebase-audit-v2/04-cli-lsp-build-and-release.md) | current | CLI、LSP、依赖、自举与发布链。 |
| [codebase-audit-v2/05-stdlib-and-packages.md](codebase-audit-v2/05-stdlib-and-packages.md) | current | std、inflate、JSON、Web 与 SHA-2。 |
| [codebase-audit-v2/06-docs-tests-and-governance.md](codebase-audit-v2/06-docs-tests-and-governance.md) | current | normative spec、文档状态、examples/packages/contract gates 与仓库治理。 |

comptime 字节常量设计：[comptime-bytes-design.md](comptime-bytes-design.md)。

纯 Dawn 字节级 BPE 分词包设计：[bpe-design.md](bpe-design.md)。

## 当前架构与流程

[v0.107.0 英文发行正文](v0.107.0-release-notes.en.md)与
[中文说明及准备状态](v0.107.0-release-notes.md)（均 proposed，尚未发布；源码默认已切 native）。

[JVM 差分输出与 perf-data 审查](jvm-perf-data-audit.md)。

| 文档 | 生命周期 | 说明 |
|---|---|---|
| [incremental-semantics-removal.md](incremental-semantics-removal.md) | current | 2026-09-27 拆除增量引擎的 opt-in 切片（体级重放、准入类别、读取日志与写日志）：三次 G3 实测为什么判它不值钱、两刀各拆了什么、留下的身份/调度/按键产物为什么是 laziness 的地基，以及不做的。 |
| [observe-removal.md](observe-removal.md) | current | 2026-11 拆除 observe 机制（`origin` 子句、`std/provenance`、observed 孪生与两端运行时）：为什么删（R4-f 之后无消费者、983 s/push、native 可空观察者 ABI）、四刀各删了什么与提交、留下的代写调用记录、随删除消失的独立改进，以及被推翻的前提与不做的。 |
| [lsp-module-memo-design.md](lsp-module-memo-design.md) | current | 2026-09-28 LSP 同步延迟刀 1：模块步骤按（输入，进入 carry）记忆，一条规则代替前缀复用的文本预算与 Java 查询规则并包含早截断；未变文本复用解析；`decl_spans` 围绕复用步骤重拼；导出面的 alias 不带源码位置。selfhost 工作区 sync 中位数 1.5 到 2.0 s 降到 0.05 到 0.39 s。 |
| [lsp-source-snapshot-design.md](lsp-source-snapshot-design.md) | proposed | 每修订共享 code points、UTF-16 映射和行起点；以生产 A/B 价值门决定是否采用。 |
| [lsp-sync-bench-design.md](lsp-sync-bench-design.md) | current | 2026-10-19 把 LSP sync 复测固化成 `scripts/lsp-sync-bench/`：selfhost 工作区场景 (a)(b)(c)(d) 与 `check/types` 全部 `pub fn` 的签名改动，报中位与 p90 并对照两层线（L-edit 100 ms，L-ws 300 ms / 类型定义 1 s），负载守卫，两个 jar 同时起、逐次交错的对照模式；不进 CI，进发版清单。 |
| [type-substitution-identity-design.md](type-substitution-identity-design.md) | current | 复合类型与签名在构造时保存 Capture/Scope 替换恒等的充分条件，保留原有语义相等与哈希；完整配对的延迟、分配收益与仍越线的 b sync p90。 |
| [lsp-references-design.md](lsp-references-design.md) | current | LSP references 与 rename 线（裁决 2026-10-03）的设计。T0 已落地（2026-10-04）：`lspq` 并行遍历补齐解析覆盖，书写类型（只读解析，类型参数作用域）、效果行与 `with handle` 的效果名（跨度从文本读回）、handler 臂名、操作调用、改名导入的 UFCS、模块别名段、记录字段名与具名实参、`let`/`var` 声明处都有 definition；收集模式 `resolutions` 不渲染签名，留给 T1 与 R 线；夹具 `lsp-resolution-coverage.py` 带四个变异体。T2（同日）：VS Code 登记 `mutable` 修饰与回落 scope，扩展升 0.1.3；Playground 网关只放行 `semanticTokens/range`、原样转发子进程 legend、按字节裁范围，CM6 按 legend 名字解码成 mark。R1（同日）：单文件 references 与 documentHighlight，按声明而非名字匹配，记录简写双向。R3（同日）：prepareRename 与 rename，只改本工程 source root 下的源码，改后在内存里重分析，新诊断或任何名字的解析变了就拒绝；selfhost 抽 20 个 `pub fn` 改名全部可编译，`fmt --check` 触发 0 次。 |
| [lsp-std-source-design.md](lsp-std-source-design.md) | current | std 的文件、缓冲区与内嵌快照源身份；VS Code 只读文档与内容能力协商；真实 LSP 阅读链、token、hover、definition、引用与改名边界。 |
| [symbol-id-design.md](symbol-id-design.md) | current | 裁决 10：顶层函数的 symbol ID 就是既有 `DeclKey` 路径（不引入序号或内容哈希），依赖图、调度、header 产物与 LSP 改为按它引用；刀序 S1 保序调度（ARC-08）、S2 真边与 SCC（ARC-01）、S3 具名 header 产物（ARC-07）、S4 TFun 带键。 |
| [emitchange-range-design.md](emitchange-range-design.md) | current | 差分门的声明作用域从「种子窗口」收窄到「本次变更」：窗口检查原样保留，另加「基编译器 vs HEAD 编译器」的范围检查，只认变更自己的提交里的 `Emit-Change`；基按事件取（PR 为 `HEAD^1`、push 为 `before`、本地为 merge-base），工具链摘要相同则跳过并印摘要；基接成 HEAD 等接线错误常驻自测拦截。 |
| [ci-budget-observer-design.md](ci-budget-observer-design.md) | current | Attempt identity, retained API records, clock validation and observed budget statistics. |
| [ci-oracle-resource-design.md](ci-oracle-resource-design.md) | current | 正确性 oracle 的 CPU 额度、framing 协议状态、外层停止器与失败 wire/raw rc 取证边界。 |
| [gate-map-dependencies-design.md](gate-map-dependencies-design.md) | current | 从示例 manifest 的本地依赖闭包推导包到示例门禁的归属，并以增删依赖和传递依赖负控固定。 |
| [prevdiff-offline-corpus-design.md](prevdiff-offline-corpus-design.md) | current | `selfhost-prev-diff.sh --corpus site` 不联网整跑：`ECO_REV` 旁钉 `backend-dawn/src` 树摘要 `ECO_TREE_SHA`，`--pack-corpus` 在联网处打包，`DAWN_ECO_CORPUS` 指向备好的 tar 时按摘要校验、不符即拒、不联网；不设则行为不变。git 元数据由运行方以真仓库提供。 |
| [gates-external-design.md](gates-external-design.md) | current | 在 GitHub 之外按该提交的 `gates.yml` 跑全部门禁：命令清单运行时派生、`uses:` 替换表、字段白名单的证据包与按多重集重算的 `complete`；维护者签名、`refs/notes/gates` 与 `verify-external.yml` 写 `gates/maintainer` status；prefix 隔离执行、锁定摘要的离线输入包与 `check-isolation` 隔离证明。 |
| [gate-drift-guards-design.md](gate-drift-guards-design.md) | current | 裁决 9：审计 `present` 锚点恰一次、锚点翻面要 `Anchor-Change(<ID>):` 声明、读源码文本的脚本清单 fail closed（`scripts/anchor-readers.txt`）；nightly 预算观测与生态语料 pin 陈旧检查，红了自动开 issue；总量棘轮：push-total / path-total 上限、`Gate-Budget` / `Gate-Retire` 声明、nightly 每次 push 的 job 秒报表；tile.yml 在 push 上按 git tree 去重（#231）。 |
| [method-size-gate-design.md](method-size-gate-design.md) | current | #241：编译器方法不得超过 HotSpot 的 `HugeMethodLimit`（8000 字节）；拆 `check_call`/`check_expr_at`/`check_stmt`/`pass_register_impls` 与一个 LSP 测试闭包，`scripts/method-size-gate.py` 按规则（非 `embed/`、非 test 块、非 vendored 包）读 jar 的 `code_length`，不留名单。 |
| [recorded-numbers-design.md](recorded-numbers-design.md) | current | 门禁不要求树复述树已决定的数字：Core golden 降为按需的 `selfhost-core-diff.sh --base`，删 README 篇数、`uncovered.txt` 表头计数与 prepared-lifecycle 的硬编码测试总数；译本摘要保留并加 `--fix-translation-digests`。 |
| [mutation-anchor-preflight-design.md](mutation-anchor-preflight-design.md) | current | 构建前在内存里执行各 `mutate.py` 登记表，证明每条变异锚点恰好匹配一次（或匹配声明的次数）；#254 迁完 `self-once`，#277 迁完并退役 `unproven`，台账只剩 `preflight`、带理由的 `self-once` 与 `not-anchor`。 |
| [record-update-design.md](record-update-design.md) | current | #257：记录更新 `{ ..r, f: v }` 是 Core 节点 `CUpdate`，不再降成「构造器 + 投影」由后端认形状；JVM 对 ≥ 31 字段的记录去 final、复制再赋值，jar 里没有 ≥ 32 个实参的方法（JDK 21 C2 的 JDK-8325467），native 由 rc 整体构造。 |
| [jvm-operand-jump-design.md](jvm-operand-jump-design.md) | current | #80 的 JVM 操作数循环跳转栈纪律：局部暂存保留求值顺序，不改变 native RC。 |
| [parser-recovery-design.md](parser-recovery-design.md) | current | 诊断批 P1（#190 #192 #193 #195 第 1 步）：语句同步按括号深度、字面量缺逗号就地恢复、头部记录字面量要括号、`=`/`..` 专门诊断、未闭合括号按缩进启发报在开括号；§5′ 两段式重解析：EOF 处仍有未闭合块时在下一个列 0 声明头前补合成闭括号再解析一次（#789 残差）。只改无效输入的诊断与恢复。 |
| [diag-notes-design.md](diag-notes-design.md) | current | #195 第 2 步：诊断的次级位置 `Diag.notes`（`Note = { msg, lo, hi }`），与主 span 同一套 owner 相对偏移；CLI 渲染 `note:` 块，LSP 按 client 能力出 `relatedInformation`；首个使用者是未闭合括号。 |
| [source-location-design.md](source-location-design.md) | current | #401 与 #396 一线：烘进产物的位置用展示路径（项目根相对 `src/main.dawn`、单文件入口目录相对 `p.dawn`、`[deps]` 为 `<包名>/<路径>`，std 无），同一项目从任何 cwd 构建字节相同；Playground 运行输出也剥工作目录。L1 已落地，L2 `panic`/`todo`/`assert` 带位置、L3 `dbg`、L4 `caller()` 默认参数为已裁刀序；不做运行期栈迹。 |
| [caller-location-design.md](caller-location-design.md) | current | 源码位置 L4：`caller()` 只能作形参的完整默认值，在调用点展开为该调用的位置；`Loc` 是编译器铸造、std/loc 拥有的不透明串 `<path>:<line>:<col>`；`panic`/`todo`/`expect` 加 `at: Loc = caller()`，省掉时产物与 L2 逐字节相同；转发显式（`at: at`），不做隐式调用者位置。 |
| [source-span-map-design.md](source-span-map-design.md) | proposed | M2：Core 的调用节点（`CCall`/`CIntrinsic`/`CForeign`）带不打印的 site（相对所属声明的偏移 + 被调名起点），Core golden、emit 语料、`__emitc` 输出逐字节不变；与「Core 无 span」裁决理由的关系、各 pass 的保留/合并/丢弃规则、给 M3/M4 侧表留的接口；第十二节 M3：`__emitc --map` 的 `.dawnmap` C 侧表（一份加 TU 表、按出现认领、对 C 文本零影响）。 |
| [explorer-page-design.md](explorer-page-design.md) | historical | M7：站点上的 `explorer.html`，Dawn 源码在左、Tile IR / C / JVM 产物在右，点调用高亮三份产物里它写出的行并可反查；`.xmap` 格式、高亮语义、键盘与手机版式。**2026-10-17 页面已撤销**（Playground 的三个标签覆盖它），文末记删了什么、留了什么。 |
| [playground-c-only-design.md](playground-c-only-design.md) | current | C 页独立 C map 表、严格 native 请求、按源码身份跨页选中与分 schema 的部署答案库；JVM 页保留 paired oracle。 |
| [playground-compile-design.md](playground-compile-design.md) | proposed | Playground 在线编译：`POST /compile` 把用户现改的代码按 C / JVM / Tile IR 编出来，沿用 `.xmap` 语义做双向高亮；runner 现状（单文件、沙箱、限额）、请求时成本实测、javap 前提、Tile IR 是运行不是编译、缺口降级、缓存与闸门、七刀序与开放问题。 |
| [playground-native-runner-design.md](playground-native-runner-design.md) | current | Playground runner 进程 native 化（C 路，K1–K5 已落地，JVM runner 已删）：systemd 套接字激活 + 一连接一进程，`read_stdin` 64 KiB 与分段到达实测、每请求进程启动 p50/p95 与 RSS、B 路 `dawnc build` 的 cc 开销实测；闸门换 `flock`、缓存先砍、部署与回滚、刀序与开放问题。 |
| [build-info-design.md](build-info-design.md) | current | 构建来源 P 线：位置串不带版本，产物旁挂构建清单（真名、声明版本或 `(devel)`、位置无关源码摘要 `s1:`，url 依赖另记 manifest `hash`）。P1 已落地：`PkgR` 带版本与来源，`dawn version -m <project-dir>` 不构建只跑 Planner；P2 已落地：jar 内嵌 `META-INF/dawn/build-info` 与 `Dawn-Version`、`version -m <jar>`、`--version` 带清单摘要 `b1:`、Playground `/health` 带 `build`，产物工具链行只写 `VERSION`（为何不写构建者摘要见 4.4）；P3 已落地：dawnc 的 native 产物带不分配的 ELF 段 `.dawn.build-info`、wasm 产物带 custom section `dawn.build-info`，`version -m <bin|wasm>`，dawnc `--version` 带 `b1:`，native-fixpoint 对清单也验 A==B==C；native/wasm 产物不写 `java` 行（#431，8.7）；含 B==C 推导与不做的。 |
| [bootstrap.md](bootstrap.md) | current | JAR/native 种子推进协议、S→A→B→C 角色与固定点；P4 源码/无源码部署/installer 三模式、显式选链及 generation 缓存，最终冻结与资格纪律。 |
| [bootstrap-input-manifest-design.md](bootstrap-input-manifest-design.md) | current | TOOL-14 的 project-only Producer 与已落地的完整 v2 launcher generation：framed digests、pre/post re-plan、可恢复 commit-marker。 |
| [native-seed-input-contract-design.md](native-seed-input-contract-design.md) | current | D12-2 K1–K5：输入、配方、双 root 冷链与双链重放；push 轻控制、显式最终输入资格、隔离 schema2 原型及生产 no-go 清单，尚未推进默认种子。 |
| [native-seed-cutover-design.md](native-seed-cutover-design.md) | current | D12-2 P：schema 2 九件、不可覆盖发布、lock 晋级/撤销/回滚与 P1/P2 记录；补裁四 P4 合同规定源码两阶段 exec B、三模式、JAR 显式并存、配对覆盖与 generation，pre0/pre1/pre2/pre3/P3/P4 刀序和消费者逐入口选链验收；默认切换仍须最终资格与观测。 |
| [native-launcher-hot-path-design.md](native-launcher-hot-path-design.md) | proposed | 源码启动器热路径迁入 Dawn 的前置设计：历史 0.552 s 证据与 stat/depfile/紧凑索引调用图，一次性与常驻方案的依赖、故障及失效合同；≤0.1 s 是待验收目标，实施仍在 P4 后。 |
| [site-prepare-native-design.md](site-prepare-native-design.md) | current | D12-3 站点 prepare 去 JVM 执行：launcher 冷产加 site 内容键副本、辅助 planner 删除前先迁 SourcePlan 独立差分、工具与目标两套输入口径、tool v2/v3 回执与损坏分类、prepare 全验与消费者核原始字节，K0 无 Java 检测器至 K6 的刀序与 CI 墙钟。 |
| [native-seed-base-design.md](native-seed-base-design.md) | current | P3-0：PR base/main push 前驱的 lock 链防删改，initial 前显式状态、缺前驱拒绝、证据档之前的事件检查及负控。 |
| [builtin-fn-value-lowering-design.md](builtin-fn-value-lowering-design.md) | current | #283 #185 #186：builtin 取作函数值时按直接调用的同一条 lowering 走（包装体是一次 `XCallBuiltin`）；comptime 解释器按 lowering 的三分对齐（有臂 / lowering 已改写 / 拒绝）；`parse_float` 的原语改为 internal intrinsic `float_of_decimal`，不再按模块路径认。 |
| [io-spawn-design.md](io-spawn-design.md) | current | `std/io` 原生进程并发原语：独立 `effect Spawn`（不破坏既有 `effect Proc`）、世代不透明 `Child` 句柄防 ABA 与僵尸泄漏、文件与 `/dev/null` 重定向避开 64 KiB 管道死锁、`waitpid(-1)` 子集回收状态缓存、基于 `bracket` 的 `with_child` 作用域守卫，以及 Native / JVM / WASI 三端边界。 |
| [std-dir-loading-design.md](std-dir-loading-design.md) | current | #206：谁回答了 `modules.txt` 谁决定整次 std 加载。带 `modules.txt` 的 `--std` 目录缺模块时一次报错并列出全部缺失模块，不再逐文件退内嵌；没有 `modules.txt` 的目录（含 cwd 下零散的 `std/*.dawn`）一个文件都不读。#291 补「缺省来源」：`--std` → `DAWN_STD`（非空）→ 内嵌，两个驱动与 LSP 同一函数，从不读 cwd。 |
| [std-math-design.md](std-math-design.md) | current | std/math 的 K1 设计契约：K0 已合并；K2 至 K6 的 intrinsic 所有权、fdlibm 来源与许可、三端 1 ulp 门禁、tileinterp 迁移和 f32 准入，含固定语料实测。实现尚未落地。 |
| [std-moved-design.md](std-moved-design.md) | historical | **已于 2026-10-07 撤回**（无外部使用者，维护者裁决；重开条件是出现大规模外部使用者），下述机制已全部删除。#211：std 的迁移提示从检查器与加载器的两张硬编码表搬进 std 自带的 `std/moved.txt`（`scope old new since until hint`），每条带到期 release，`dawn test selfhost` 对照 `VERSION` 到期即红；现有条目全部过期已删；`scripts/std-moved-check/` 要求上一 release 有、这一版没有的 pub std 函数必须在 `moved.txt` 里有提示或 `no-hint`。 |
| [derive-walker-design.md](derive-walker-design.md) | current | #199 #200：lowering 里 Eq/Ord/Hash/Show 四份平行的派发与结构 walker 合成一份：描述记录 `Rel`、统一派发 `rel_at`、`components` 结构遍历与四种 fold；四处有意差异（Show 不剥 opaque、Show 在 ground 不可展开处先问字典、兜底各异、Hash/Ord 的 tag 处理）作为数据保留；`fresh_sym` 顺序不变，Core 除 `ir.lower` 外逐字节不变。 |
| [runtime-intrinsics-design.md](runtime-intrinsics-design.md) | current | 运行时 intrinsic 契约——每个 primitive 归哪个运行时模块。**表已从 `emit.dawn` 的 `(class, method)` 收成 `types.dawn` 的 `Rt`/`Intr`（文中的 `rt_intrinsic_target` 是旧名，已不存在）；§8 的三步 Move 表已被 [core-move2-design.md](core-move2-design.md) 更正**。 |
| [core-move2-design.md](core-move2-design.md) | historical | 上面那张表里「Move 2 控制流/match」的**结账盘点**：主体已随 Core IR Phase 0 落地；残余 `CSProtect`（error-model 的 C2）已于 2026-07-31 裁决**关档不做**。`bracket` + `with` + 当时的 `fn` 尾闭包随 v0.39.0/v0.40.0 发布；尾闭包拼写后来由 #206 尾块取代。 |
| [trait.md](trait.md) | current | trait/impl/derive 与 `Ord`。§落地记录里 Float 比较那段已被实现取代（见文内标注）。 |
| [tutorial.md](tutorial.md) | current | 上手教程，**英文正本**。标 `dawn run` 的代码块由 `scripts/doc-check.py` 真编真跑并核对 `output`。 |
| [tutorial.zh-CN.md](tutorial.zh-CN.md) | current | 上面那篇的**中文译本**。改教程先改英文，再改这里；两者不脱节由 `doc-check.py` 的 transl 检查盯着。 |
| [codebase-audit.md](codebase-audit.md) | historical | 2026-07-25 的全仓审查，76 条逐条带当时的处置结论；保留证据与排期，不作当前风险台账。 |
| [audit/README.md](audit/README.md) | historical | 上面那份旧审查遗留待办的历史作业计划：十三份材料的索引、依赖、修复顺序与“不做”理由均保留；当前顺序看审查 v2。 |
| [audit/native-plan-overlap.md](audit/native-plan-overlap.md) | current | 2026-07-25 审查方案与 native 计划的重合登记；文件头链接当前实现与后续边界，下文冻结顺序按历史阅读。 |
| [native-cli-design.md](native-cli-design.md) | current | 原生命令行入口的帮助、参数边界、制品身份与 JVM 能力的显式拒绝合同。 |
| [native-install-migration.md](native-install-migration.md) | current | 下一次发布的安装资产生效范围、dawn 命令迁移、进程与终端、显式 JVM 调用和编辑器参数配置。 |
| [native-backend-plan.md](native-backend-plan.md) | current | native 自举主线的历史方案与落地日志；状态摘要绑定 main 源码及提交，覆盖共享 Core IR、自举与后续 C extern F0–F3，并区分安装默认入口和 Java 包文档的待办边界。旧阶段估时不作今日余量。 |
| [native-driver-plan.md](native-driver-plan.md) | current | B 线驱动补全与后端契约的落地记录。K-B1–K-B5、K-B7 的实现及 K-B6 后续独立 C extern 交付见文件头源码与提交；保留当年刀表和 D7 推迟理由，安装默认入口仍是后续工作。 |
| [c-tu-split-design.md](c-tu-split-design.md) | current | 裁决 ffi-llvm 4.c：emitc 仍发一份文本，由共享头与 K 个以分界行隔开的段组成（拼回去仍是合法单 TU），K 只取决于程序大小（nmain 实测 15），切点按发射顺序累计字节等分，脚本与驱动切成 K 个 `.c` 并行 cc，不开 LTO。外部 runner实测 4 核编整个 dawnc 69.4 → 14.7 s、产物运行时间不变、产物与并行度无关；ThinLTO 快 16% 但字节随目标文件路径变，交给 4.a。刀序：发分界行、脚本并行、驱动并行（等 Proc spawn/wait）；**刀 1、刀 2 已落地**（2026-10-05，`scripts/cc-units.sh`，本机 4 核编 nmain 82.4 → 16.6 s，§十）。 |
| [native-inline-design.md](native-inline-design.md) | current | native 性能线刀 1：`dawn_idiv`/`dawn_imod` 进 `dawn_rt.h` 内联（标量循环非 LTO 下 0.755 → 0.147 s，发射的 C 与 cc 时间不变，已落地）；RC 快路径（dup、递减型 drop）做成 `-DDAWN_RT_INLINE_RC` 开关（自举负载 −21%，但 nmain cc CPU +83%）；10-11 裁决：用户构建与 release-native 默认开，CI 测试构建仍关，nightly 门盯发布配置；`-flto` 评估结论不做默认（nmain 4 核 11 → 48 s，ThinLTO 字节随路径变）。 |
| [native-opt-level-design.md](native-opt-level-design.md) | current | `dawnc build`、`run`、`test` 的 cc 优化级别开关：只开 `-O0`/`-O1`/`-O2`，默认三处都仍是 -O2（测试档与发布档同 flag），不进 `dawn.toml`、不透传任意 cc 参数；已落地；flash_attn 的 `dawnc build` 集群实测 -O2 约 30 s、-O1 约 17 s、-O0 约 8 s，输出逐字节相同，推到生产机 -O0 约 10 s，贴着 B 路重开线。 |
| [native-incremental-cc-design.md](native-incremental-cc-design.md) | current | `dawnc` 原生编译提速：`infer.dawn` 合并预扫描与反向调用图 Worklist、`cdriver.dawn` 单趟游标切片与流式写出、`nmain.dawn` 按内容寻址的 `.o` 目标文件缓存（`DAWN_CC_CACHE_DIR` / `DAWN_NO_CC_CACHE`、原子重命名与只读降级，开启前后 ELF 逐字节一致）。 |
| [frame-slim-design.md](frame-slim-design.md) | current | native 栈帧瘦身（R1a）：`DAWN_RETURN` 在普通返回时把槽数清零使清理扫描成死代码（rbtree 3.951 → 3.046 s），不会 raise 的函数（Core 上的全程序最大不动点，`c/quiet.dawn`）整个不挂清理（cfold 0.595 → 0.343 s）；`DAWN_OWN_CHECK` 检查「普通出口槽全为 NULL」；五个变异体让 LeakSanitizer 变红；全去清理的消融不再更快，槽着色因此不做。 |
| [native-iter-rc-design.md](native-iter-rc-design.md) | current | native 性能线刀 2：`for x in xs` 与 `xs[i]`/`get` 的 RC 往返。两处借用推断盲区（列表原语整函数钉 owned、impl 方法不进表）各修一次，每次元素访问 dup 10.97 → 5.97，nbody 每步 297 → 124 dup，墙钟 nbody −22%、listf `for` −19%、自举负载 −6.5%；`leaf_for` 每层 3 次 dup 留作下一刀（rc 的借用投影或 dup/drop 融合）。 |
| [perceus-reuse-design.md](perceus-reuse-design.md) | current | native 性能线刀 3：ADT/记录的 reset/reuse 与借用的模式绑定。实测基线（update 链每步 5 次分配、tree 每节点 1 次、`leaf_for` 每层 3 次 dup），手改 C 的投影（update −66%、tree −60%、listf mode1 总时间 −47%），自编译上界约 2.5%；前置两条（赋值交接、自尾调用循环交接）、三个 PR 七把刀、七个原开放问题已裁决（ruling-perceus-reuse-20261007）。PR-A、PR-B、PR-C 已实现（update 稳态零分配，tree 复用率 100%，实现记录见 §十）。 |
| [tuple-scrutinee-design.md](tuple-scrutinee-design.md) | current | native 性能线：tuple 字面量作 `match` scrutinee 时按分量匹配，不再造元组（在 lowering 做，JVM 与 native 共用；任一分支绑整元组、顶层 or 或宽度不符则退回物化）。实测 tuple_scrut 微基准 1.178 → 0.041 s，deriv 2.329 → 1.913 s（−17.9%），自编译在噪声内；已落地。 |
| [native-immediates-design.md](native-immediates-design.md) | current | native 性能线刀 4：擦除位置（类型变量、闭包、证据槽、cell、`Array` 元素）的 Int 与 Bool 改成低位标记立即数，63 位放不下的 Int 回落堆盒子（Int 仍是 64 位回绕，wasm32 上立即数 31 位）。调研原型 counter 3.292 → 1.792 s（callgrind 每迭代 861 → 389 条指令）；读 header 或读盒子的检查点清单与逐点变异体矩阵；不做无参构造器立即数、小整数缓存、Float 立即数、GHC 式指针标 tag（ruling-native-immediates-20261011）。 |
| [jvm-base-plan.md](jvm-base-plan.md) | current | **A 线**：收缩 JVM 后端的可信底座——V49（classfile major 61 → 49）可行性审计的结论与三个代价数、九条被推翻的预设、K-A 刀表。**已 done**：K-A0/K-A0.5/K-A1/K-A3/K-A5/K-A4/K-A6 与 K-A7 期 1/2/3 全部落地，K-A2 取消，`dawn/tool` 已退出 jar 与可信底座（`b66f1d7`）；K-A8.1/K-A8.2 把帧 oracle 装回来并升到 major 52（§5.10、§5.11），K-A8.3 把 52 买回来的接口静态方法登成语料与门禁（§5.12）——K-A 刀表至此全部结清。 |
| [jvm-writer-errors-design.md](jvm-writer-errors-design.md) | current | JVM 发射的容量错误分类、原 cause 与栈保全、显式诊断目录和确定性合成回归；不把通用诊断改进当作未知故障的根因修复。 |
| [std-pruning-design.md](std-pruning-design.md) | current | 按程序裁剪 std：一次可达性走图，两个后端的 emit 边界上按模块 + 按函数裁；根是用户模块，加上发射器直呼的十个 `std/pvec` 名字（只在程序里可能出现 List 时才加），`--stdlib` 与无 target 两条全留；顺手把字典副本的归属从「先遇到的」改成确定性的最小 owner（issue #69）。check 与 lowering 一字未动，所以 Core golden 不动。 |
| [check-cold-start-design.md](check-cold-start-design.md) | current | `dawnc check` 的冷启动剖面（native，空程序约 0.5 s 中 std 的 lex/parse 约 40%、check 约 40%）与两刀：内嵌 std 时语法错误的文件不加载 std（2 ms），内嵌 std 不查 test 体与两个只加诊断的报告（−21%）；不做的：check 端按导入裁剪、快照/磁盘缓存、并行 parse 及其理由，以及 C0 的线还差多少。 |
| [check-std-prune-design.md](check-std-prune-design.md) | current | 重开 check 端 std 按需加载：基座（内建类型属主、认领内建头的模块、prelude 属主、lowering 的 hamt/pvec，各自从声明处读出）恒载，其余模块仅当模块图（含路径依赖）导入时才载；孤儿守卫与全量/裁剪差分门（差分抓到 emitc 字典顺序依赖 std 加载集合，改按键序）；实测 native 空程序 check 962 到 655 ms、emitc fib 735 到 398 ms（load 12 至 15）；不做的：惰性函数体、AST 缓存、C0。 |
| [sum-type-format-design.md](sum-type-format-design.md) | current | 和类型单行首竖线的格式器规范化、换行边界与 golden 验证（#74）。 |
| [fmt-chain-folding-design.md](fmt-chain-folding-design.md) | current | `dawn fmt` 的点链折行（裁决 2026-10-08）：只按宽度 100 触发，链接点 = 紧跟 `)` `]` 后缀 `?` `!` 的 `.f(`，只折最外层、每调用一行、行首 `.`，不碰作者的多行布局，幂等；`reflow` 内单次预扫描实现。含 `?`/`!` 交互与「不做的」。 |
| [qualified-function-value-design.md](qualified-function-value-design.md) | current | 模块限定函数值的解析、两轮泛型推断与包依赖回归（#66）。 |
| [perceus-design.md](perceus-design.md) | current | native 的内存管理（精确 RC + 复用分析）。五刀已全部落地，关账在其 §8；仍是该子系统的权威说明。 |
| [control-freight-design.md](control-freight-design.md) | current | #71：控制运行时与效果证据跟随已有的函数可达性遍历，未使用的声明不增加类文件。 |
| [slab-residency-design.md](slab-residency-design.md) | **current** | #10 的 measurement-first 调研与落地：把 lexer 小活集的 RSS 拆成 eager 64 KiB layout、空 current、每类 empty cache、rounding 与 `madvise` 五份；以 lexer/compiler/持久红黑树矩阵裁定 fresh slab 按 32 KiB 增量 materialize，保留 hot path、empty cache 与退役策略。 |
| [slab-decay-design.md](slab-decay-design.md) | current | Koka 差距 R2：empty slab 缓存从「每 class 固定留 4 块、超出立刻 `madvise`」改为按区间最小值衰减（每 1 s 清扫一次，释放区间内从未被用到的富余，下限仍是 4 块）；binarytrees 缺页 595,164 → 24,743、墙钟 −39%、峰值 RSS 不变；爆发之后的归还、快路径代价、小活集静默 RSS 与未解决项（完全静默进程不还）。 |
| [native-loop-control-design.md](native-loop-control-design.md) | current | native RC 的 `unloop` 只拆 match 一次性循环，保留仍被源码 `break`/`continue` 指向的循环与 C 标签。 |
| [rc-operand-unwind-design.md](rc-operand-unwind-design.md) | current | #68：后续操作数提前返回时释放先前提升的引用，保留自引用赋值的最后使用转移。#467：为顺序提前求值的 owned 操作数在 C 里放进 `dawn_own` 槽，raise 或丢弃 continuation 时由 unwind 释放。#482：构造器、元组的会 raise 的实参在分配之前求值，不再泄漏半成品对象。 |
| [native-operand-snapshot-design.md](native-operand-snapshot-design.md) | current | #84 的操作数值快照：后续赋值不能改变前置值，借用引用沿用 RC 临时绑定清理。 |
| [function-value-arity-design.md](function-value-arity-design.md) | current | #87 的函数值与效果操作参数上限；在检查期报告，保留宽参数直接调用。 |
| [core-lint-design.md](core-lint-design.md) | current | Core/ABI 校验器两刀：刀 1 静态对账（intrinsic 三处分区含 comptime、JVM 运行时符号、FnN 上限从 `types.fn_interface_arities` 派生）；刀 2 `DAWN_CORE_LINT=1` 时 lowering 之后的 well-formedness（`ir/lint.dawn`，字典形状、证据行与槽、调用个数、配对、Never 规则下的绑定）。十二个历史缺陷的变异补丁各自变红，全语料与 selfhost 零误报；只在本机与 nightly 开。 |
| [fuzz3-reduce-design.md](fuzz3-reduce-design.md) | current | bug 率对策 §7.3 刀 2：fuzz3 失败程序按读回的生成器语句树做层次 delta debugging，谓词保「同一种分歧」（kind 加归一化签名，exit 加两边退出码）；多个候选改名进一个程序批量编译，拒绝按诊断行号、崩溃按消息里的函数名记到候选上；产出 spike-native 语料与 `known-red.txt` 草稿（人审入库）；接在 nightly fuzz3 红之后，6 分钟预算。 |
| [builtin-privileges-design.md](builtin-privileges-design.md) | current | 裁决 6：`Ord[Bool]`/`Ord[Bytes]`、`Unit` 进标量表、derive 表驱动、opaque 不继承 `Show`、`f[T](x)` 诊断。 |
| [range-bound-order-design.md](range-bound-order-design.md) | current | SEM-18 的 range `for` 边界求值顺序、共享 Core 修复与 compiling mutant 契约。 |
| [for-pattern-design.md](for-pattern-design.md) | current | SYN-13 的定稿：`for` 复用完整不可反驳 pattern、隐藏 loop locals、空 alternative 的 token recovery、限定 constructor completion、Core placement 与 28 条独立负控。 |
| [conditional-pattern-design.md](conditional-pattern-design.md) | proposed | 尚未实现的 let-else、if-let、while-let 方案：跨语言取舍、作用域与 Never 失败分支、效果和捕获传播、match/while 展开，以及诊断、fmt、LSP 验收边界。 |
| [parameter-pattern-design.md](parameter-pattern-design.md) | proposed | 尚未实现的不可反驳参数模式与 `_`：命名函数和 lambda 共享文法、按槽计算 arity、重复绑定与 refutable 拒绝、默认值前缀、捕获合同，以及 doc/hover 签名与 LSP 验收。 |
| [companion-test-file-design.md](companion-test-file-design.md) | current | issue #1127 伴生测试文件 `foo.test.dawn` 设计与四刀落地记录：1 对 1 孤儿即错、单向只读子 `Cx`、双向导入隔离、声明白名单、`<mod_path>$test` 双端测试、LSP 跨文件支持与 M9 缓存失效，以及常驻回归接入边界。 |
| [comptime-assert-design.md](comptime-assert-design.md) | current | `comptime assert(cond)` / `comptime assert(cond, msg)` 顶层声明与块内语句设计：复用隔离帧检查与确定性 `interp.dawn` 求值器、失败报精确诊断与调用链、通过后在 Core 降级阶段彻底擦除（零运行时字节）。 |
| [compiler-weight-baseline-design.md](compiler-weight-baseline-design.md) | current | #230 的严格重量基线与 dependency re-exec 堆继承：Phase 1 固定 release 产物、递归进程树 RSS、逐角色堆与 VAS、启动时间和 JSON schema，Phase 2 让子编译器继承父 JVM 的实际最大堆并由真实 `jcmd` 负控固定。 |
| [effects-soundness-design.md](effects-soundness-design.md) | historical | #188 的修法：具名效果的两个 soundness 缺陷（标签轴对函数值不设防、减标签的人不是应答的人）与「B 极简」三刀（注解位禁标签、闭包创建点结算、`verify_effects` 整行核对）。三刀里的前两刀已被 2026-08 的 V1′ 证据包路线翻转，本文是**翻转前**的设计记录；缺陷仍已修好，当前权威在 spec.md §6。 |
| [effect-params-design.md](effect-params-design.md) | current | RX-10-B（效果参数）的范围与决策点，**五刀全部落地**（刀 5 于 2026-08-20 收官）。三件载荷里 `effect Yield[T]` 判为出局（另一根轴，另立任务）；枢纽决策 5「效果参数被实例化时谁供证据」裁为 A0 + A″（规则丙：行里每个关联效果投影恰好一格擦除证据，调用点供给；A0：trait/impl 方法的行可带普通效果变量），拼写按十门语言的跨语言调研从 A′ 的 trait 参数表改为 A″ 的关联效果（trait 体内 `effect E` + impl 体内绑定 `effect E = !X` + 行里投影 `!C.E`），四个机制问题已裁定并各带重开条件。刀 5 的落地记录与三处实测偏离在刀 5 节末尾。 |
| [never-return-design.md](never-return-design.md) | current | SEM-14 已裁决方案的实现记录：return-only `Never` 的语义边界、JVM bottom call 终止 seam 与验证矩阵。 |
| [native-failure-design.md](native-failure-design.md) | current | #193 的修法：native 失败运行时的三个 P1（ARC-03 消息截断 / ARC-04 嵌套覆盖 / ARC-05 恢复泄漏）实测是**两件事**——载荷所有权与「longjmp 不跑清理」。刀 1 载荷对象化 + 路线 A3（`-fexceptions` + cleanup + ForcedUnwind）；路线 B（Result ABI）不做，重开条件写在 §4.3。载荷契约随刀 2 进 spec.md §9.8.1。 |
| [dom-bridge-design.md](dom-bridge-design.md) | current | UI DSL 第 4 层的边界：wasm reactor（`dawnc build --target wasm --reactor`）+ 纯消息传递 + 不用 `externref`，以及 `packages/tea-dom` 作为 `tea_core` 调和器的第二个消费者。记下契约对 DOM 缺的两件事（带 key 的子节点配对、住在终端包里的 `diff_step`）与 wasi-sdk 钉在 34 的实测理由。 |
| [handler-state-design.md](handler-state-design.md) | current | handler 局部状态：臂如何在两次操作调用之间攒东西。两个客户（lexer 诊断收集、视图 DSL 子节点收集）由用户 2026-08-29 立项，同日五问全裁（§8）。勘察结论 D.0：尾恢复档里两次 raise 之间唯一共享的对象是每次安装的 `ev$E` 记录，而语言今天没有可观察的可变堆对象，所以任何设计都先买同一个格子原语（照 `ev_get` 的内部 intrinsic 体例，不进 builtin 镜像）。**裁的是 handler 域 `var` 加一条强制逃逸禁令**（格子被闭包捕获是编译错误、不能作为值传出词法域），参数化 handler 关档：它在尾恢复档里只剩一个退化形，而那个形制逐字等于 Eff 2015 年删掉的 resource。`?` 早退按 local state interpretation 丢状态，重入按「尾恢复档下臂够不着自己这次安装」条文化。拼写终裁 = 格子写在 handler 花括号内、臂之前（Effekt 的邻接 `var` 形因归属判不出来被否）。刀 A（格子原语，两后端加运行时）、刀 B（语法）、刀 C（检查器语义：作用域、读写改写成 cell intrinsic、逃逸禁令）已落地。动刀前那条证据逃逸疑点已结案（§7.6，evidence 没有第二出口，判决性探针 P-E3 证明证据由调用点供给、不随闭包走）；§7.7 的兜底守卫三选一裁为 (c)（不兜底：证据要第二道网是因为它不可拼写、语料够不着，格子可拼写且已有 golden 诊断加负控）；`cell_take` 的适用条件在 §7.8 收窄成三条（必须在本次安装的臂里、出现恰好一次、不在 lambda 或循环下），三条各有负控；#466 补第四条「右侧不能失败」（§7.9：窗口里的 panic/fault 被受管计算内部接住会留下空槽，修法与收益账在该节）。三路跨语言勘察（Koka / Effekt / OCaml 5 / Unison / Eff / Links）在 §10，十条探针在 §9，三处被实测推翻的旧勘察各带补注。 |
| [named-args-design.md](named-args-design.md) | current | #207 的方案：具名实参推广到 `Sig` 支持的 callee + 默认参数（合成 `f$default$k` 零元纯函数）。四条用户终裁在其 §9：实参求值顺序改**写序**（本批唯一 Emit-Change）、单层名、默认值任意纯表达式、std 采用另批。 |
| [named-arg-sigil-design.md](named-arg-sigil-design.md) | current | 具名实参、record 值字段与模式统一使用 `=`；一代种子过桥、离线迁移工具与工具展示边界。 |
| [std-defaults-design.md](std-defaults-design.md) | current | 标准库默认参数收敛的总纲：哪些「后缀一个名字」的族合成一个带默认参数的函数（A 组）、哪些先补语言能力（B 组：默认值引用前面的形参、`parse_int` 迁 std、尾块前向匹配）、哪些不合（C 组：返回类型、方向、实参类型不同）；刀序 K0–K19 与回填状态。K0 已落地：`Sig.param_defaults` 携带默认值源码原文，签名渲染 `name: T = expr`（超 40 码点截断并补齐闭合符），LSP 新增 `signatureHelp`。 |
| [inflate-default-cap-design.md](inflate-default-cap-design.md) | current | inflate 3.0.0：四个解压入口与 `zip.entries` 的 `cap` 默认改为 `Some(DEFAULT_CAP)`（16 MiB），`None` 显式表示不设上界；`zip.entries` 的上界管全部条目总量；命中默认的报错点名默认值与出路；16 MiB 的依据是今天 `bytes.Buf` 的每字节内存倍数；§5 是 #405：pkgfetch 一次解进内存的上界降到 32 MiB 并进 inflate-contract，`Buf` 换真字节缓冲的方案留后；§5.6 是 10-04 的两后端复测（含两个上界叠加的最坏组合与最小堆）与门的收紧（拒绝原话须点名 pkgfetch 自己的上界）；§5.7 是分块 `Buf` 落地；§5.8 是刀 3：按新倍数把 `DEFAULT_CAP` 放宽到 64 MiB（inflate 3.1.0）、pkgfetch 上界放宽到 128 MiB，最坏是诚实解包，`-Xmx2g` 余量约 70%。 |
| [lsp-auto-import-design.md](lsp-auto-import-design.md) | current | 2026-10-05 LSP 补全提示未导入的 std 模块成员：裸词给 `str.trim`、`str.` 给成员，各带插入 `use std/str` 的 `additionalTextEdits`（随列表发，不推迟到 resolve）；只限 std（不扫 packages 与依赖）；已导入优先（sortText 2 对 4）；按首字符过滤、词为空时回 `isIncomplete`；`use` 插入位置与 `dawn fmt` 不重排的书写顺序相容；已导入模块的 `alias.` 也列成员；Playground 一个事务插两处。 |
| [lsp-hover-design.md](lsp-hover-design.md) | current | LSP 悬停与内联提示的总纲：类型之外 hover/inlay 还能给什么、刀序 A1–A4 与 B 组前置、不做的（内存布局、字符名、隐式 drop 等）。A1 已落地：hover 显示 const 与 comptime 块的值（只读分析已算好的 `CheckedMod.ct`，跨模块与 std 同读；按类型渲染 `CValue`，整数 ≥10 附十六进制，超 80 码点截断并标长度；求值失败或模块有错时说明原因），仍是单个代码围栏。A2 已落地：字面量 hover 在类型下加一行值（Int 的十进制与 `0x`/`0b` 回显、Char 的码点与 UTF-8 字节、Float 的最短拼写与是否恰为一个 double、String 的码点数与 UTF-8 字节数）。A3 已落地：声明的 `##` 文档进 hover（围栏 + `---` + 正文，照 rust-analyzer；无文档时回包逐字节不变；fn、type、构造器、字段（文档注释 D2 起；与所属声明同行、没有自己文档的构造器或字段，hover 回退显示所属声明的文档）、const、trait 方法等，跨模块与 std（含内嵌）同读；附着规则挪到 `front/docs` 与 `dawn doc` 共用；先做字符串预检、按文本记忆注释表；超 50 行或 4000 码点按行截断）；契约 helper 统一取第一个 ```` ```dawn ```` 围栏，Playground 分开显示代码与文档。A4 已落地：`textDocument/inlayHint`，`let` 推断类型与 lambda 形参类型（已标注跳过，超 25 码点或含错误不显示）、调用处的具名效果行（纯调用、只 `!io`、效果多态不给）默认开，参数名默认关；开关走 `initializationOptions.inlayHints`；只回请求 range 内的、顶层声明级剪枝；Playground 网关放行并用 CM6 widget 按可见范围去抖请求。A5 已落地（文档注释 D4）：文档正文里的 `` [`name`] `` 在 hover 中改写成指向声明的 `file://` 链接（`#L行,列`，与 go to definition 同一查找；解析器 `driver/doclinks` 与 `dawn doc` 共用，在文档所在模块的作用域解析；解析不到或没有文件的原样保留），Playground 去掉链接目标只留代码。D7（文档注释 D7）：补全项经 `completionItem/resolve` 懒取文档（`data` 只放 uri 与 `use` 行的模块路径；列表本身不带文档），signatureHelp 带函数整体文档（不做逐参数文档），`use` 行的模块路径 hover 显示模块文档、选择性导入的 trait 与 effect 也带文档；三处与 hover 共用 `site_doc`；Playground 网关逐字段重建 resolve 的项，CM6 info 面板懒加载显示。 |
| [doc-comments-design.md](doc-comments-design.md) | current | 文档注释现代化的总纲（D1–D5 已落地）：行尾 `##` 不是文档、成员文档、pub 必有文档、`` [`name`] `` 链接，以及以声明命名的测试（`test f { ... }`）作可执行示例：只能指本模块的顶层声明或 `T.Ctor`，解析不到是编译错误，`dawn test` 报作 `example f`，`dawn doc` 给 pub 声明发布 `examples`，站点渲染成代码块。末尾「不做的」：注释里的 doctest、块属性、约定小节、弃用标记等。 |
| [tail-block-design.md](tail-block-design.md) | current | #206 的方案：裸 `{ ... }` 尾块（Kotlin 式，含 `{ x => }` 参数头）落到既有 `attach_trailing`，区分机制 = 头部禁记录字面量的开关扩义（`ns`→`nb`）。用户终裁在其 §13：方案乙、guard 位不禁；期 2 的最终口径是 `fn` 不再属于表达式，尾块是唯一 trailing form。 |
| [match-arm-separators-design.md](match-arm-separators-design.md) | current | SYN-10 的定稿：match 臂只由物理换行或逗号分隔，尾逗号合法；删除 FIRST(pattern) 邻接，并以三类 delimiter-aware recovery 与绝对 grammar corpus 固定边界。 |
| [syntax-window-design.md](syntax-window-design.md) | current | 裁决 2 的语法破坏性窗口（v0.78.0）：五个硬关键字降为上下文关键字并对账三份关键字表、删 `$name` 插值短形（fmt 窗口内迁移）、记录只用 `{}` 与构造器只用 `()`、或-模式前导 `\|`、局部 `fn` 具名效果；各条的 AST 变化、fmt 迁移、Emit-Change 与种子顺序。 |
| [int-min-literal-design.md](int-min-literal-design.md) | current | SYN-08 的定稿：三进制共用无溢出 magnitude parser，仅直接一元负号消费精确 `2^63` marker；双后端与生成 C 契约固定 `INT64_MIN`。 |
| [lsp-framing-design.md](lsp-framing-design.md) | current | TOOL-07 的定稿：共享层在 stdin read 前限制 8 KiB header/64 MiB body，严格解析重复 `Content-Length`，并把不可重同步的 framing failure 固定为一次错误后关读循环。 |
| [source-plan-design.md](source-plan-design.md) | current | TOOL-10 的定稿及 2026-08-09 架构修订：独立无 Java 的 `compiler-plan/` 先形成唯一最终图，再从选中 `PkgR` 收 Java 坐标。 |
| [tile-wheel-cache-design.md](tile-wheel-cache-design.md) | current | #70 的 tileiras wheel 缓存、固定版本与摘要校验、离线安装负控及热缓存 CI 预算观测。 |
| [lsp-workspace-design.md](lsp-workspace-design.md) | current | TOOL-05/06 的已实现设计：canonical `(project, source_root)` workspace、captured `ProjectPlan`、共享 `Program`/诊断与 target-scoped `JsigLease`。 |
| [playground-lsp-design.md](playground-lsp-design.md) | current | #11 的已落地设计：一个 browser buffer 对一个隔离 native LSP process；stdlib Python 窄 gateway、严格 wire/lifecycle/admission 与 fallback；v0.70 WSL2 100-run 开发证据已记录，生产 cgroup 仍须上线前复测；第 12 节为一次性预热沙箱池与正常 close 原因日志。 |
| [playground-string-state-design.md](playground-string-state-design.md) | current | #83 的插值字符串状态栈、括号匹配根因与真实编辑器回归。 |
| [playground-panes-design.md](playground-panes-design.md) | current | Playground 三条栏间边界（样例列表、生成代码、控制台）可拖动：Pointer Events 覆盖鼠标与触摸、键盘与 ARIA separator、最小尺寸夹紧、按宽/窄布局记比例（`localStorage` 失败回退默认）、双击复位；编辑器与生成代码滚动条差异的来源与统一（Firefox 标准属性、WebKit 伪元素）。 |
| [play-lsp-client-design.md](play-lsp-client-design.md) | current | Playground 接 `@codemirror/lsp-client` 的分刀（补全表懒加载 → 换会话核心 + `sanitizeHTML` → signatureHelp / references / rename 逐项放行）与每刀判据。刀 1 已落地：内置补全表成为按需 chunk，只在 LSP 未连上、断线或请求失败时拉取，首屏 `playground.js` gzip −17.96 KiB（147,862 → 129,475）；LSP 在线时不再补未导入模块的限定名。刀 2（会话核心）、刀 3（signatureHelp：网关回包白名单与长度上限，客户端手写浮层，因为库自带的会问服务端上次收到的文本）与刀 4（references：回包只留本缓冲区位置，面板手写，同一理由）也已落地。刀 5（rename：回包两种 `WorkspaceEdit` 形状都只留本缓冲区编辑、超限整体拒绝而不截断，一次事务应用；真服务端对 `untitled:` 缓冲区仍拒绝 rename）已落地，五刀完成。 |
| [public-surface-design.md](public-surface-design.md) | current | SEM-07 的定稿设计：World/StdOnly/Module audience、opaque nominal args、exporter-side surface validator、精确诊断与 doc/LSP 消费边界。阶段一、二已落地（§十五 记实现现状、`EffectRef` 临时 fallback 与两条无见证者的分支），doc/LSP 过滤是阶段三。 |
| [atomic-write-design.md](atomic-write-design.md) | current | TOOL-13 的定稿：manifest/lock 的 same-directory 原子写。宿主能力两件新增（`io_temp_file` 独占创建、`io_copy_permissions` 不跟随链接的权限搬运），算法在 `std/io.atomic_write_file`（stage → read-back → 权限 → 单次 rename，失败一律清理且原文件不动）。symlink fail-closed、hardlink detach，不承诺持久性、不做 CAS。**调用点迁移被种子纪律推到下一轮**，理由在其末节。 |
| [delete-outcome-design.md](delete-outcome-design.md) | current | LIB-07 的定稿：`io.delete` 以 `Deleted` / `NotFound` / `Err` 区分成功、缺失与 host refusal，底层仍保留 Bool intrinsic ABI。 |
| [cli-arity-design.md](cli-arity-design.md) | current | TOOL-04 的定稿契约：`check`/`fmt` 为 1..N，`test`/`doc` 的 selector 互斥，`build`/`emitc` 恰一个 target；两端保留独立 argv parser，由绝对 exit/stdout/stderr oracle 防止共谋假绿。 |
| [run-argv-boundary-design.md](run-argv-boundary-design.md) | current | TOOL-03 的定稿契约：`run` 只在 target 前解析 compiler option，以 `--` 开启逐字透传的 program argv；JVM 一次顺序解析且 dependency re-exec 保留原始 rest，两端独立 parser 由绝对 oracle 约束。 |
| [std-audit.md](std-audit.md) | current | std 交付方式、判据与 S5 历史骨架；文件头按 main 实现核对分层、Iter、文档与跳转、加载来源及 io 补件，不把旧等待条件当作当前待办。 |
| [stdlib-impl-notes.md](stdlib-impl-notes.md) | current | std 里几个函数**为什么长成这样**：被否掉的写法、实测数字、逼出今天形状的两后端分歧。std 的 `##` 注释只留契约，这些话从那里搬来。 |
| [site-home-design.md](site-home-design.md) | current | 首页「Horizon」落到站点生成器：一片天的结构、仅首页的亮暗两套 token 与切换、动效清单（reduced motion 与无脚本的终态）、每个数字的生产者（`scripts/site-figures.sh` 经环境变量注入，空则构建红）、GPU 源码从 `examples/projects/gpu_fake` 切出、JetBrains Mono 自托管、唯一外部脚本 `home.js`；偏离定稿与不做的。 |
| [gpu-page-newapi-design.md](gpu-page-newapi-design.md) | current | GPU 页按 `tileir` 0.8.0 补「写一个 kernel」一节：七个要点各配 `kernels.dawn` 里哪段被门禁覆盖的真代码（vadd、softmax、matmul、histogram 的函数与派发臂，保维归约指回 flash_attn 调用图），占用率规则只写一句不新增 kernel；迁移表、别的 kernel 调用图、性能数字不上页的理由。 |
| [site-pages-design.md](site-pages-design.md) | current | 首页以外的页面落到「Horizon」：短天空带与页头（eyebrow、标题、导语、译本说明）、亮暗 token 收进 `style.css` 全站共用、`theme.js` 与内页的 view transition 圆形展开（首页保留日月轮转）、渲染器的节号/锚点/表格容器/状态框/删除线/时间线列表、可运行代码窗、`/history.html` 由时间线文档生成；不做的。 |
| [site-cdn-design.md](site-cdn-design.md) | current | 整站走 CDN 的仓库侧前置：CDN 不做 WebSocket，所以 Playground 的四个 `/api/*` 端点搬到独立 origin；构建变量 `DAWN_SITE_PLAY_ORIGIN`（空则挂载点逐字节不变，设则绝对端点、非法 origin 构建红）、前端由 run 的 URL 推出 check/health/lsp、源站须满足的 CORS 契约、`play-live-check` 与 `redeploy.sh` 的可配置健康 URL；2026-12-14 第八节：Cloudflare HTML 缓存下的分段上传、显式清理与回读、`DEPLOY_HOST` 与 API origin 分离、五端点；不做的。 |
| [play-multi-endpoint-design.md](play-multi-endpoint-design.md) | current | Playground 前端多端点 `/api/health` 竞速选优与运行期故障切换：保留 `data-endpoint`，新增可选 `data-endpoints`、`data-version` 与 `DAWN_SITE_PLAY_ORIGINS`（不设时逐字节不变）；400 ms 版本宽限、2500 ms 截止、30 分钟 `sessionStorage` 仅存已验证且匹配版本、单飞切换、5 分钟抑制期、每页最多 2 次切换、LSP `initialize` 超时提至 6000 ms；离线测试与不做的。 |
| [site-search-design.md](site-search-design.md) | current | 站点搜索的正文索引（刀 4 生成器侧）与 `search-body-<lang>.json` 资产契约：位置数组六段的清单（版本、片段目录、节表、段落数、块目录、块名单）加按词序切的倒排块与按节的文本片段（格式 3）、节 = 每页导言加带锚点的 h2–h4（锚点取自 `render_doc` 同一次调用）、段落与摘录截断规则、`body_terms`（汉字单字 + 刀 2 的 `tokens`）及两张分词样例表、给刀 5 的查询约束、大小预算与实测；不做 Pagefind、JS 库、bigram。 |

## 旧审查设计材料（`docs/audit/`）

2026-07-25 全仓审查衍生的方案、裁决与复审记录。下表只登记路径、覆盖、材料类型和
破坏性边界；设计任务结果读各文档文件头与正文，当前 finding 状态只读
[审查 v2 总纲](codebase-audit-v2.md)。历史依赖见 [audit/README.md](audit/README.md)，
与 native 计划的边界见 [audit/native-plan-overlap.md](audit/native-plan-overlap.md)。

| 文档 | 覆盖 | 材料类型 | 破坏性边界 |
|---|---|---|---|
| [audit/web-api-v2-design.md](audit/web-api-v2-design.md) | WEB-03/04/06/07/09/10 | API 设计 | 是（packages/web 代际迁移） |
| [audit/lsp-robustness-design.md](audit/lsp-robustness-design.md) | LSP-01/02/04 | 鲁棒性设计与负控记录 | 否 |
| [audit/nominal-types-design.md](audit/nominal-types-design.md) | LANG-04/05 | nominal/Char 方案与裁决记录 | 是（字面量与公开类型边界） |
| [audit/module-access-design.md](audit/module-access-design.md) | LANG-06/07 | 模块访问设计 | 否（语法与能力放宽） |
| [audit/package-integrity-design.md](audit/package-integrity-design.md) | PKG-02/04 | cache/lock 完整性设计 | 否 |
| [audit/application-syntax-design.md](audit/application-syntax-design.md) | SYN-02/03 | application 语法设计 | 否（语法放宽） |
| [audit/purity-boundary-design.md](audit/purity-boundary-design.md) | LANG-01 P0 + ARCH-06 | purity boundary 设计 | 是（语言能力收窄） |
| [audit/error-model-design.md](audit/error-model-design.md) | ERR-02/03 + LANG-02 | 错误模型设计 | 是（公开错误与 cast API） |
| [audit/lowered-ir-design.md](audit/lowered-ir-design.md) | ARCH-01/02/03/04 | Core IR 补充材料 | 否（发射输出保持不变） |
| [audit/ceval-trampoline-verdict.md](audit/ceval-trampoline-verdict.md) | purity boundary 的 comptime 栈方案 | 收益重估与裁决记录 | 否 |
| [audit/re-audit-2026-07-30.md](audit/re-audit-2026-07-30.md) | RP/RX/RC/RD 共 53 条 | 第二轮复审记录 | 否（只读审查） |
| [audit/re-audit-b-decisions.md](audit/re-audit-b-decisions.md) | 复审 B 批八条契约件 | 裁决记录 | 依各契约件 |

## 特性设计与实现理由

| 文档 | 生命周期 | 说明 |
|---|---|---|
| [bytes-design.md](bytes-design.md) | historical | 一等 `Bytes`（M7 序 4）的动码前设计；权威条文在 spec §9.5.1。 |
| [cast-interop.md](cast-interop.md) | historical | 把 `as_XXX` 家族收敛成一个泛型 `cast` 的设计。失败行为已被 LANG-02 改成 `Result[T, ForeignError]`，文中相关各处已就地订正。 |
| [pure-ffi-design.md](pure-ffi-design.md) | historical | `unsafe_pure` 与 builtin→stdlib 迁移的地基，四个阶段于 2026-07-22 关账；`unsafe_pure` 与 route C 已于 2026-09-24 删除。 |
| [sourceview-design.md](sourceview-design.md) | historical | 切片器收敛：内部位置货币整体换成码点索引，UTF-16 只在 LSP 出线边界由 `SourceView` 重建。 |
| [streaming-design.md](streaming-design.md) | historical | 流式请求体（WebDAV PUT 恒定内存）的草案。 |
| [streaming-response-design.md](streaming-response-design.md) | historical | 流式响应（GET 代理下载恒定内存）的草案，上一篇 §六留的尾巴。 |
| [unwrap-design.md](unwrap-design.md) | historical | 互操作 Option 解包，后缀 `!`；权威条文在 spec §8.2。 |
| [varargs-design.md](varargs-design.md) | historical | 传可变实参；权威条文在 spec §9.3。 |
| [builtins-to-stdlib.md](builtins-to-stdlib.md) | historical | 「为什么有这么多 builtin」的回答与迁移路线。**文中的 builtin 计数别当现状**，这条曲线此后被 intrinsic 契约掉了头。 |
| [stdlib-naming.md](stdlib-naming.md) | historical | 平铺名破坏性重组为模块限定式（v0.4.0 双拼写、v0.5.0 删平铺名）；§五另记第二批改名的沿革，§六是第三批：std 形参名审计、20 处改名与 `Param-Change` 冻结门（v0.80.0，#210）。 |
| [trait-v2-design.md](trait-v2-design.md) | historical | 八刀，`==` 走 `Eq` bound；权威描述在 spec §3.5 与 trait.md。 |
| [semantics-closure-design.md](semantics-closure-design.md) | **current** | S1：把一件事的 N 份定义收成一份。§9 那张表的步 1–5 已落地，**步 6 只做了一半**；§10–§12 是这条线的尾款。 |
| [assoc-types-design.md](assoc-types-design.md) | **current** | `type Item` 与投影 `T.Item`，两刀均于 2026-08-02 落地；运算符 trait 的前置。 |
| [staged-for-design.md](staged-for-design.md) | **current** | `for` + `var` 写设备循环：`StagedIter`/`StagedVar` 两个 prelude trait，检查器把循环体改写成交给 `staged_for` 的闭包、把体中提到的外层 `var` 改写成按声明序打开的格子；编译器刀于 2026-10-06 落地，包接入随 tileir 0.11.0 完成；设备条件由 staged if 独立设计完成，权威条文在 spec §3.5、§4.5、§4.7。 |
| [staged-if-design.md](staged-if-design.md) | **current** | staged `if` 语句与值形式：StagedCond/StagedResult 协议、两臂共享格子、确定赋值、效果与诊断；S0/S1 编译器协议、S2 Tile 纯分支与结果槽不变性、S3 token 合流、条件访存与循环及保守 fork 冲突规则，S4 最终承诺覆盖与验收边界。 |
| [literal-system-design.md](literal-system-design.md) | **current** | 数字字面量没有自己的类型、按期望定型：`FromInt`/`FromFloat` 两个 prelude trait，二元运算向有类型的一侧让步，纯 impl 编译期折叠（`let b: U8 = 300` 是编译错误）；L1 于 2026-10-06 落地，权威条文在 spec §1.5、§4.3。 |
| [arith-operator-traits-design.md](arith-operator-traits-design.md) | **current** | `+ - * / %` 与一元 `-` 背后的六个 prelude trait（`Add`…`Neg`），各带同名关联效果；opaque 不继承算术；刀 1 于 2026-10-06 落地，权威条文在 spec §3.5、§4.3。 |
| [bitwise-operator-traits-design.md](bitwise-operator-traits-design.md) | **current** | 七个按位与移位 trait，独立 Amount、关联效果、Int 原生快路与刀 1 的种子边界。 |
| [tileir-011-design.md](tileir-011-design.md) | **current** | tileir 0.11 一次破坏性发布的排期（已全部落地，PR A 与 B 随 0.11.0 发布）：`StagedIter`/`StagedVar` 实现与 `for` + `var` 迁移（S2）、`Tile`/`Idx` 的运算符与字面量 impl（L3）、std `INFINITY`/`NAN`、格式与值类型统一（`std/dtype`、同名见证常量、`FP16` 改 `F16`、`Tile[F64]` 改 `Tile[Float]`），含 flash_attn 前后对照、全仓迁移计数、tile-golden 逐字节不变的变异体证明、刀序与 PR 切分、开放风险。 |
| [tileir-k4-design.md](tileir-k4-design.md) | **current** | tileir K4：kernel 的运行期标量参数。设计时的入口只有指针、标量只能烧成常量或经缓冲区读入；设计了 `Scalar` 角色与 `scalar` 读取、`KParam` 入口签名、`LaunchArg` 启动参数、五刀与台账影响、七个已裁问题；刀 1 到 4 随 tileir 0.12.0 落地，刀 5（flash_attn 的 scale 迁成运行期标量）之后做了，落地记录在 §9。 |
| [dtype-unify-design.md](dtype-unify-design.md) | **current** | GPU 元素格式与 std 值类型统一：规则（类型位置写值类型、值位置写格式名）、依赖方向、`pub(pkg)` 铸造、`HasDtype`、只存储格式；U1/U2 已随 tileir 0.11 落地，本篇复核 10-06 调研的盘点数字与六条语言事实（v0.85.0 种子重测），U3（类型化传输，i64 精确）已按 gpu-typed-transfer-design 落地；U4（常量带宿主值类型）先量再做：`f_const(BF16, 0.1)` 记录原始 f64、字节码写出处舍入所以字节不变、199 个 golden 文本零变化，随 tileir 0.13.0 落地。 |
| [gpu-typed-transfer-design.md](gpu-typed-transfer-design.md) | **current** | GPU 宿主传输类型化（U3a）：`copy_from_host(DeviceBuffer[T], List[T])`/`copy_to_host -> List[T]` 取代 `List[Float]` 通道（设计时叫 `upload`/`download`，缓冲类型叫 `Tensor[T]`，最终命名见文档状态行与顶部改名说明）。编码放 `DeviceBits`（位型契约，与 `HasDtype` 并列于 `std/dtype`，不扩 `HasDtype`、不让 `Dtype` 带闭包）；`ScalarDtype` 不并入但共用位型来源；线格式 `Bytes`、小端、f64/i64 一视同仁；假设备存字节、参考通道不动；调用点计数、`dtype_diff` 越过 2^53 的判词、刀序与负控、5 个待裁问题。§10 追加 f32 缓冲（2026-10-20）：就近偶数、NaN 载荷不承诺、层 2 由 `vadd_f32` 给出。 |
| [gpu-runtime-prims-design.md](gpu-runtime-prims-design.md) | **current** | GPU 运行时四项薄原语：`device_info`（设备拓扑查询）、`kernel_attrs`（不执行即查驱动资源属性并立即卸载模块）、`cuEvent` / `time_gpu_ms`（带 `bracket` 句柄安全保障的 GPU 硬件事件计时）与 `copy_bytes_from_host` / `copy_bytes_to_host`（零装箱裸字节带偏移 DMA 传输与双重越界 fail-closed 校验），零改动 `effect Gpu`。 |
| [gpu-incremental-ledger-design.md](gpu-incremental-ledger-design.md) | **current** | GPU L0 两层内容寻址增量账本：`shared_base_hash` + `family_hash[k]`，将单家族三卡录账从全量重跑收窄至改动家族增量验证，并由 9 项 fail-closed 负控与 0 孤儿覆盖审计守护。 |
| [gpu-g14-1-gemm-design.md](gpu-g14-1-gemm-design.md) | **current** | GPU G14-1：matmul 与 flash 的计划表由字符串/布尔分派改为 `Arch` 与 `MmElem`/`FaElem` 类型化（纯重构，黄金逐字节不变）；bf16 输入 f32 累加的 `GemmElem` 工厂（累加类型是关联类型 `D.Acc`）与三种融合 epilogue；类型负控、数值变异体、三卡验证；工厂迁出测试语料的评估。 |
| [gpu-g14-2-mm-tail-design.md](gpu-g14-2-mm-tail-design.md) | **current** | GPU G14-2 第二刀：matmul 与 GEMM 工厂放宽 M/N/K 整除守卫（读侧 PadZero、写侧靠 view 越界屏蔽、K 循环宿主端上整除）；既有字节不变判据、尾块 golden、设备家族与三条负控。 |
| [gpu-g14-2-epilogue-tail-design.md](gpu-g14-2-epilogue-tail-design.md) | **current** | GPU G14-2 第三刀：融合 epilogue（恒等、缩放、偏置加 relu 转 bf16）在 M/N/K 都不整除时的正确性；不改库；偏置读越界值进不了有效输出的论证与等价实验；缩放尾块 golden 与设备 kernel、三条 epilogue 尾块负控。 |
| [gpu-g14-2-fa-tail-design.md](gpu-g14-2-fa-tail-design.md) | **current** | GPU G14-2 第四刀：库 FA 序列尾块、softmax 前负无穷掩码、Q 写屏蔽；精确隔离与一般长度两 ulp 分层判据、三卡负控。 |
| [len-trait-design.md](len-trait-design.md) | proposed | std 范围统一 `len`（裁决 2026-10-09，K1 设计稿）：prelude 加注入的 `Len` trait，各类型写 impl；`Len[List]` 在 lowering 里直接塌缩成 `len` intrinsic 以保 List 点位逐字节不变，impl 体只调内部名 `list_len`，comptime 燃料与 18 处 selfhost 测试失败的对策，未量项交 K2。 |
| [bulk-array-bytes-design.md](bulk-array-bytes-design.md) | **current** | 数组/列表与 Bytes 的批量转换（U3d 通用化；K0 到 K6 已落地，K7 是条件刀）：RtBytes 整数/浮点打包拆包四原语加 RtArray 的 `array_extend`/`array_slice`，宽度与字节序为参数，不改值表示；`bytes_from_array` 与 `gpu_*_host` 删除；语义合约、验收线、K0 到 K7 刀序、B/C 的处置。 |
| [listarr-design.md](listarr-design.md) | current | List 与 Array 的 std 可见互转：internal 原语 `list_to_array` / `array_to_list` 进共享 list primitive 表，等于 `pvec.to_array` / `from_array`，`from_array` 改按 32 块建；`std/bytes` 与 `std/mem` 的转换循环删除；1M 元素实测与目标线对照。 |
| [mem-capture-scope-design.md](mem-capture-scope-design.md) | current | #847 的 K1 至 K4 与 R4 语义和 oracle：有限捕获作用域类型、受限 Scope binder、按域消解 Mem、控制边界与 Java SAM 捕获闭合（13/13 `mem_k1_*` 全翻转）。 |
| [mem-buffer-design.md](mem-buffer-design.md) | proposed | 平铺数值缓冲与 `Mem` 效果（可变数组线 K1）：bcrypt 在 JVM 慢约 10 倍的根因是读写都装箱且无 O(1) 按位置写，装箱数组即使就地写也只有约 2.6 倍。方案 = `std/mem` 的 `I64Buf`（JVM `long[]`、native `int64_t[]` 的 RC 对象，借用形参）加 `Mem` 效果，`with_mem` 内部消解所以对外纯；不改 `Array`/pvec。逃逸四规则（结果类型不得提及缓冲、用户不能装 `Mem` handler、缓冲不入 effect 操作签名与 handler `var`、不过 `use java`）与十条变异体负控；越界两后端同文案 panic；native 用头文件 `static inline` 而不开 LTO；与批量打包线的缓冲端点；bcrypt 迁移草图；K2 到 K6 刀表与验收（JVM <= 1.5 倍、native <= 1.2 倍 jBCrypt）、7 个待裁、14 条不做。引 K0 实测（JVM 约 1.05 倍、native 无 LTO 约 1.7 倍），并写明 K0 未覆盖的五处。 |
| [flash-attn-ideal-audit.md](flash-attn-ideal-audit.md) | current | flash_attn 对照理想写法与 Triton 教程的逐行复核：scale 迁成运行期标量参数的前后对照，A2 后的共享泛型主体与两套固定数值策略、P4-c 尺寸工厂、P3 exp2 状态及保留的历史问题。 |
| [flash-generic-merge-design.md](flash-generic-merge-design.md) | current | A2 后保语义合并 flash 主体、闭包与录制组装；固定两套数值策略及严格静态实例调用图。 |
| [flash-attn-bf16-front-design.md](flash-attn-bf16-front-design.md) | current | 读者面只展示 BF16/F32，小布局录制、独立数值检查、严格来源与历史性能归档。 |
| [flash-attn-slim-s2-design.md](flash-attn-slim-s2-design.md) | current | 普通 flash 的三维存储、单例 tile 轴投影、静态值形状查询和严格来源契约。 |
| [fa-host-plan-design.md](fa-host-plan-design.md) | current | S1 分离算法 tiles、宿主 plan 与历史证据，迁移应用性能过滤并保持设备产物。 |
| [operator-traits-design.md](operator-traits-design.md) | historical | `[]` 背后的 `Index`，第六个 prelude trait；权威条文在 spec §4.8。 |
| [prelude-namespace-design.md](prelude-namespace-design.md) | historical | 函数命名空间的「一道门」与追加兼容性，三刀于 2026-08-02 完成。 |
| [effects-window-design.md](effects-window-design.md) | current | 裁决 4、5 的效果窗口：`io` 是唯一的环境效果、效果原子按声明表分类；效果限定名与通用的选择性引入改名 `use m.{x as y}`；`catch_panic` 去 `!io`；`with_fs_real`/`with_gpu_real` 效果多态；删除 `unsafe_pure` 与 `--comptime-ffi`；`main` 只在入口模块保留。 |
| [qualified-effects-design.md](qualified-effects-design.md) | current | Module-qualified effect references, shared resolution, and incremental validation for issue #145. |
| [unused-imports-design.md](unused-imports-design.md) | current | 裁决 8：未使用的 import 是编译错误（按名、含 `use java`、test 算使用、模块有其它错误时不报、无逃生舱），test-only 反向边挪进兄弟测试模块，LSP 删除 code action。 |
| [self-recursion-design.md](self-recursion-design.md) | current | 每条路径返回前都调用自己的函数或 impl 方法是编译错误（同一已解析符号、按 Rust `unconditional_recursion` 的定义、效果调用算出口、互递归不做），typed 树遍 `check/selfrec`，selfhost 自检墙钟无可测差异。 |
| [effects-design.md](effects-design.md) | historical | 用户具名效果 + `with handle`，尾恢复档；权威条文在 spec §6.5，教程见 tutorial §17。 |
| [structured-concurrency-design.md](structured-concurrency-design.md) | proposed | C02 结构化任务合同：scope 闭合、合作式取消与资源交付、续延消费权、不挂起清理、单调 deadline、子错误与监督；仅固定语义，尚未批准任务或调度器实现。 |
| [oneshot-design.md](oneshot-design.md) | current | 一次性恢复（one-shot resumption）的**勘察结账**：四路勘察给出本仓第一批实测数字（JVM `Continuation` 70–460 ns、native 影子栈税 15%/5%/2–4%、传染面 1.45%），排除全栈复制/侧栈/wasm 非 CPS 三条路线，路线为 yield 冒泡；2026-08-31 用户立项，§9 六问全裁毕，施工中。 |
| [core-move2-design.md](core-move2-design.md) | historical | Move 2 的结账与 `CSProtect` 关档。 |
| [arch-split-design.md](arch-split-design.md) | historical | ARCH-01 拆 `Cx` + ARCH-02 拆 `Gen`，**取代 lowered-ir-design.md §3.2 的六组件方案**。这一块里唯一仍值得整篇读的，理由见下。 |

生命周期以每篇自己的文件头为准，上表由 `doc-check.py` 逐篇与它对账。表里 historical
的那些：写作当时的取舍成立，文中的行数、性能数字和「现在是什么样」的描述**不保证仍然
准确**。特性本身的权威描述在 spec.md。

**上表最后一行的「仍值得读」是什么意思**：[arch-split-design.md](arch-split-design.md)
（2026-08-03 十二刀落地）不只是「为什么这么拆」，还是一份**怎么在没有行为门禁的
地方证明重构是恒等变换**的作业记录：归一化全量 Core 不变量、五语料逐字节对拍、
以及 §5.4 那条「我们以为有门禁看着、实测两个都看不见」的自我更正。
下一次动编译器大结构之前读它的 §5 与 §10。

## 包

源码包在仓库根的 `packages/` 下，每个包一个目录、一份 `dawn.toml`，经 `[deps]` 引用。
**各包「是什么、怎么引用」写在包自己的 README 里，英文正本**（对外层，见 CLAUDE.md 的语言约定）；
本节只收与包有关的设计文档。fspath、json、sha2 在编译器自举闭包里（`selfhost/dawn.toml`、
`compiler-plan/dawn.toml` 的 `[deps]`），改它们要能被当前种子编译。

各包 README：[fspath](../packages/fspath/README.md)、[inflate](../packages/inflate/README.md)、[json](../packages/json/README.md)、[sha2](../packages/sha2/README.md)、[tea-core](../packages/tea-core/README.md)、[tea-dom](../packages/tea-dom/README.md)、[tea-term](../packages/tea-term/README.md)、[tileir](../packages/tileir/README.md)、[tileref](../packages/tileref/README.md)、[web](../packages/web/README.md)。

| 文档 | 生命周期 | 说明 |
|---|---|---|
| [package-design.md](package-design.md) | current | 源码包（`[deps]`）与 Maven 依赖（`[java-deps]`）的清单与解析。 |
| [clock-design.md](clock-design.md) | current | 时钟：两个读数原语 `io_clock_wall_ns`（纪元纳秒，可倒退）与 `io_clock_mono_ns`（单调，两后端同为 `CLOCK_MONOTONIC`/`nanoTime`），std-only、comptime 拒绝；std/io 第六个效果 `Clock`，单调读数是 opaque 的 `Instant`、`elapsed_ns` 饱和到 0、`instant_at_ns` 供假 handler；tea-dom 浏览器垫片补 `clock_time_get`。不做 sleep、BOOTTIME、毫秒、元组返回。 |
| [random-effect-design.md](random-effect-design.md) | current | 随机字节：原语 `io_random_bytes(n) -> Bytes`（JVM `SecureRandom.nextBytes`，native `getrandom(2)` 仅 `ENOSYS` 回落 `/dev/urandom`，失败 `dawn_fault`，`n < 0` panic），std-only、comptime 拒绝；std/io 的 `Random` 效果只有一个操作 `random_bytes`，生产 handler `with_random_real`，测试装确定性 handler；tea-dom 浏览器垫片补 `random_get`。不做 UUID/UUIDv7、`Entropy` 名、`Result` 返回、整数浮点原语。 |
| [io-prims-design.md](io-prims-design.md) | current | native B2 的 io 原语一批：`write_stdout`/`flush_stdout`（缓冲、结束与 `io_run` 前送达，不进 `Console` 的理由）、`append_bytes`（路径追加对写句柄，选无状态）、`read_range`（越界为空，负参数 panic）、`file_size`（只认常规文件）、`disk_space`（statvfs 对 `Proc.run df`，选 statvfs）、`sleep_ns`（进 `Clock`）；`Fs` 15 到 20 个操作、`Clock` 2 到 3 个；契约 `scripts/io-prims-contract` 的三后端对拍、256 MiB 内存实测与负控；web 的 `stdio_transport` 与块式 `stream-body`。 |
| [ffi-extern-design.md](ffi-extern-design.md) | current | C extern 的规格（F0 设计稿加公开头已落地，F1 起未实现）：语法 B `fn f(..) = extern c "sym" else e` 的文法、fmt 与 LSP；边界类型、效果行恰为 `!io`、可见性只许私有或 `pub(pkg)`；借用语义与 NUL 结尾升格为 ABI 保证；`dawn_x_` 前缀加 `DAWN_EXTERN` 的符号隔离；`CExtern` 节点与选臂 pass、JVM 的拒绝或回退；清单 `[native] sources`；`dawn_ffi.h` 的 API 表、围栏与 `dawn_panic` 的唯一用途；契约 `scripts/ffi-header-contract` 的三构建与五个负控；种子零轮；F1 到 F4 的验收与负控；不做的。 |
| [fs-real-path-design.md](fs-real-path-design.md) | current | #207 刀 2：身份路径要解析 symlink（`Fs` 加 `fs_real_path`，`canon_identity` 退回 `canon`）。handler 臂集必须等于声明的 op 集，而 selfhost 的 `driver/fsmem` 自带一个 `Fs` handler、被种子 std 与 HEAD std 各编一次，所以分三个 release：R1 把表 handler 搬进 `std/memfs`；R2 让 selfhost 换用它（`check_memfs_twin` 随副本退役），给 `Fs` 加 op、两后端加 `io_real_path`（wasi 上一律 `Err`），`std/memfs` 加链接模型；R3 改身份点。附 #297：`walk_dawn` 不下钻指向目录的链接。 |
| [tea-block-children-design.md](tea-block-children-design.md) | **current** | 视图 DSL 的子节点该不该由尾块发出（类 Compose 形状）。三条路线各自的墙：效果发出法卡在收集型 handler 在尾恢复档不可表达、效果不带类型参数、效果变量上装不了 handler（十二个探针的实测答复逐条在册）；块产生列表法过不了语法歧义那道线；停在列表的得失。用户 2026-08-29 逐条终裁（§8）：路线二关档、handler 局部状态立项归效果系统、参数化效果缓裁比价、验收认转写不变为必要条件加直驱腿。 |
| [package-visibility-design.md](package-visibility-design.md) | current | 裁决 1 的包内可见档 `pub(pkg)`：包 = 一个 `dawn.toml` 单元、判定只在 import 边界一处、SEM-07 audience 表扩 `Package` 一档、doc/LSP 只发 `pub`；末尾是下个种子后收 ARCH-N05/N12/LIB-13 的前置报告与回填（N12 以「白盒探针住在包内」收掉）。 |
| [web5-design.md](web5-design.md) | current | `packages/web` 第五个 major（`web5 / 5.0.0`）：四个 seam 收 `pub(pkg)`、opaque `Response` 与 `ServerHandle`、构造处单点校验（status 200..599、帧头、method token）、定长流与截断日志、body 上限只收正数；受检 header 类型不做的理由。 |
| [web-core-split-design.md](web-core-split-design.md) | current | `packages/web` 第七个 major（`web7 / 7.0.0`）：JDK server 拆成独立包 `packages/web-jvm`（`web_jvm / 1.0.0`），`web` 纯 Dawn，整包 native check/doc/test 通过；流式响应体改成拉取式 `BodySource`（比较了推送式与「核心声明抽象类型」两种）；破坏面清单；不在加载器里加后端排除机制的理由。 |
| [web-read-pos-design.md](web-read-pos-design.md) | current | web 8 的 BodySource.read(pos, n)、纯 Dawn Bytes/文件源、双后端位置与关闭负控及 256 MiB 双向摘要/内存验收。 |
| [web-reactor-server-design.md](web-reactor-server-design.md) | current | `packages/web` 原生 HTTP/1.1 Keep-Alive 反应堆服务器设计（`web/reactor_server`）：基于 `std/net` `epoll` + 用户态 `ctl` 纤程实现零 `async/await` 染色长连接复用、块缓冲读与单写合帧、空闲/读头超时结构化取消、`max_connections` 令牌背压与 `ServerHandle` 优雅停止，复用 `web/exchange` 线协议校验并保持双后端兼容。 |
| [tile-backend-design.md](tile-backend-design.md) | current | 接 CUDA Tile IR 后端的立项设计：用户 2026-09-02 裁决分阶段路线（kernel 体是 `!Dev` 效果函数，宿主运行期记录成 Tile 程序）、第一里程碑 vadd f64 端到端、`std/narrow` 立即做、本机 GPU 对拍走台账门。刀 1 已落地：`std/gpu` 的 `Gpu` 效果、`Dtype`、幻影 `Tensor[D]` 与纯的假设备 `with_gpu_fake`。刀 2 已落地：`packages/tileir` 的 `Dev` 效果、`TileProg`、记录 handler 与 Tile IR 文本渲染器，`scripts/tile-golden` 两后端逐字节钉文本。刀 3 已落地：`lower` 指令表（渲染器与写入器共用）与 `bytecode` 字节码写入器，`scripts/tile-golden` 加字节码 golden 并由钉版本的 `tileiras` 编成 sm_86 cubin（层 1），CI 新 job `tile`。刀 5 已落地：`d_for / d_for2` 与索引算术、记录 handler 的区域栈（token 穿过循环携带值）、`For` 的降低 / 渲染 / 字节码区域编码，第二个 kernel `sum` 与 `std/gpu.sum_ref` 逐位同序；`d_if` 未做。刀 4 管线已落地：`RtGpu` 八个 intrinsic、原生运行时 `dlopen libcuda`、JVM 拒绝类、`with_gpu_real`、`scripts/tile-gpu-diff` 对拍脚本与台账、CI 台账门；GPU 对拍本身待驱动（本机 560.94 在 `cuModuleLoadData` 被 `CUDA_ERROR_INVALID_IMAGE` 拦住，台账第一行如实记录）。刀 6 已落地：`gpu.BF16` 标记与 `Tensor[BF16]`、`std/narrow` 的 bf16 位模式编解码、宿主 `Bytes` 打包（两个 `Bytes` 版 intrinsic）、假设备按缓冲格式舍入并把格式交给参考实现、`vadd_bf16` kernel 的文本 / 字节码 golden 与 cubin、对拍脚本的 bf16 语料；六刀全部落地，层 2 待驱动。**刀 7a 到刀 15 也已落地，正文（尤其 §6.2 三层门、§6.6 两档判词、§7 刀序表）是它们的权威记录**：边界与 mask、归约与超越函数、二维 tile 与 `mmaf`、任意 stride 的指针梯子、整数 tile 与 i32 缓冲、宿主加宽（多输出 / 原地 / f16 / i8 / u8 与 `ftof`、`mmai`）、gather / scatter（数据相关索引，**零新 opcode**：`offset` 的偏移操作数换成一个从缓冲里读出来的 i32 tile）、`scan`（0x5E，前缀扫描，多一个 `reverse` 属性；三条设备实测写在 §6.6：区域的第一个参数是累加器而不是元素、identity 不参与第一个位置的折叠、**浮点前缀和不是顺序左折叠因而只有容差档**）、原子操作（`atomic_rmw_tko` 0x08 与 `atomic_cas_tko` 0x07，取址方式同 gather / scatter；这是第一对允许两个 lane 指向同一个元素的操作，13 Histogramming 是射程内唯一需要它的题，`atom_diff` 因此把「语料真有冲突」做成了可测量的两半：主语料的冲突计数被钉在零以上，同一个 kernel 再跑一遍无冲突的控制语料，变异体在前者上必须红、在后者上必须绿）、`erf` 的**组合实现**（**零新 opcode**：Tile IR 没有 `erf`，`tileir/dev.erf` 是 Abramowitz-Stegun 7.1.26 的五项有理式乘 `exp(-x^2)` 加奇对称的一个 `select`；这是树上唯一一个主语是「近似」而不是「设备做什么」的公开函数，误差 1.5e-7 由层 2 量出来钉住，本机 1.380e-7，参考实现必须是另一个近似之外的意见，所以 `std/gpu.ref_erf` 用的是精度 4e-15 的全正项级数）、**多 launch 的判词**（**包、假设备、真机 handler、运行时四层一行没改**：它们今天就能跑多 launch，缺的是宿主怎么*说*一个序列、判词怎么*判*一个序列。`scripts/tile-gpu-diff/seq_diff.dawn` 把序列做成数据（具名缓冲、一条 launch 一个 `Step`、`repeat(n)` 的长度是宿主值），一次上传、N 次 launch、一次下载、一个判词，中间结果从不离开设备；**档位是操作的性质不是 launch 数的性质**：73 APSP 十六次 launch 仍是逐位档，另外四条含 `mmaf` 的按端到端量容差。四条变异体全是序列这份数据的变换，红集 17/24 按名字钉死，其中 `launch-order-swapped` 在 APSP 上**不红**是代数结论：Floyd-Warshall 的轮次可交换）；**刀 17 是第二刀多 launch，它的结论是价钱**（同样零新 opcode、四层一行没改）：一个注意力变体是一条**关于分数的规则**，所以 53 / 55 / 59 / 112 各只加一个打分 kernel，第二、三次 launch 直接复用刀 16 录好的 `attn_softmax` 与 `attn_context`；92 只有两次 launch（它没有 softmax），25 是这一族里唯一不是矩阵乘的一条。六道题七个 kernel，变异体矩阵 24 格长到 48 格、红集 17 长到 39，九个绿全部落在已经在案的三种形状里（无依赖的对照序列、Floyd-Warshall 的可交换、以及 grid 变异体在后续 launch 幂等处隐形，本刀新添两例：只读第一根 grid 轴的 `attn_context`，和一根都不读的 `cce_mean`）。**刀 18 把已经付过钱的机制花掉**（同样零新 opcode、四层一行没改）：七道单 launch 的题（11 3D 卷积、18 稀疏矩阵向量乘、48 / 49 二维三维子数组和、54 SwiGLU、64 权重反量化，外加 75 稀疏矩阵稠密矩阵乘，它的 `A` 是稠密缓冲区、参考实现就是 `torch.matmul`，所以它是 `matmul` 在另一个形状上、一个 kernel 也没加）与一道三 launch 的题（12 多头注意力：一个头是一个**列切片**，也就是一个基址加一个行 stride，中间那次 launch 直接用刀 16 的 `attn_softmax`，因为各头的分数块首尾相接、按行做 softmax 不必知道行属于哪个头）。八个 kernel，零条新变异体：负控是把它们塞进五个既有族的变异体表，结果有三条：`ladder-strides-reversed` **预言红、实测绿**（mask 的坐标也走同一条 stride 梯子，跟着一起换轴，所以抵消要么全发生要么不发生，方 tile 就是全部条件）、`gather-mask-dropped` 头一次有了**会 gather 的控制**、两条 erf 变异体头一次有了 **kernel 级的控制**。**刀 19 把「机制齐了只是没写」那一桶清零，并且第三次花掉多 launch 的复用**（同样零新 opcode、四层一行没改）：14 多智能体模拟与 38 最近邻是同一个 N×N 成对形状的两个客户（一个 block 一个 agent / 一个点，一条 lane 是一个**配对**，自己那一对靠「打一个必输的分」去掉；后者是树上唯一读 f64 写 i32 的 kernel）；26 多头交叉注意力是刀 18 的头布局在**两个序列长度**上，80 分组查询注意力把 KV 头放到第三根 grid 轴、组内序号放到第一根（`Idx` 上没有除法，所以等式反过来写），两者的第二次 launch 都是刀 16 的 `attn_softmax`；109 GRPO 的第三次 launch 是刀 17 的 `cce_mean` 一字节没改（负号折进第二次 launch，因为负号精确），这是第一次**非注意力**的复用；20 K-Means 是第一条 `repeat` 体为**两次** launch 的序列，也是 `apsp` 之外第二条逐位档的序列。十个 kernel、零条新变异体，两条结论：`reduce-identity-wrong` 的红集**不是**「归约的操作数是不是算出来的」（`agent_step` 三次求和折的都是 `select`，字节移动、设备不动，是绿，刀 7b 到 18 的那条解释就此推翻）；序列变异体矩阵 52 格长到 **68 格**、红集 43 长到 **58**，十个绿全在案的三种形状里，其中 `kmeans` 的 grid 绿是**为了让变异体守规矩而制造出来的**幂等（质心缓冲区只有四个元素，store 必须带 `c < KM_K` 的 mask，否则那条把 64 个 block 抄过来的变异体会越界写，那是崩溃而不是答错）。**刀 20 是第四刀多 launch，它把复用花到最尽，并补上判词的一个洞**（同样零新 opcode、四层一行没改）：96 INT8 KV-Cache 注意力是第一条缓冲区格式不齐的序列（int8 缓存加逐位置 f32 scale；有符号扩展写成 `(u ^ 128) - 128`，不加 `extsi`），中间那次launch 仍是刀 16 的 `attn_softmax`；111 Softmax 注意力反传是**七次** launch 三个输出，只加两个 kernel，其中第四次 launch 是 `attn_scores` **第二次**（`dP` 本不该除 `sqrt(d)`，但消费它的 `dS` 那一行对 `dP` 线性，于是把除法提前、末尾那次删掉，答案一模一样），第六次是 `attn_context`，第三与第七次是同一个新 kernel 跑两遍；56 线性自注意力是三次launch 两个 kernel，复用在**操作数**上（列和就是与一列 1 的乘积，所以第二次 launch 是第一次换一个全 1 的实参）；33 最小二乘是第一条 launch 不是流水线而是**高斯消元**的序列，长度`2 + n_features`，主元下标走一元素 i32 缓冲区（`apsp_step` 那个形状的第二个客户），也是第三条逐位档序列，而它**靠代数不靠语料**（十次 launch 里没有一次归约，四个算术操作 IEEE 754全要求正确舍入，顺序两边都由下标固定，实测 miss 恰好 0.0）。九个 kernel、零条新变异体，两条结论：`Seq` 的 `read: String` 改成 `reads: List[String]`，因为一道有三个输出的题不能靠看其中一个下判断；序列变异体矩阵 68 格长到 **84 格**、红集 58 长到 **72**，十二个绿全在案的三种形状里。**刀 21 是两块整的 transformer**（同样零新 opcode、四层一行没改）：74 GPT-2 块十二次 launch、93 Llama 块十七次，比此前最长的序列还长七次，而二十九次 launch 里六次用的是既有 kernel（`attn_softmax`、`gqa_context`、`swiglu_act` 与第一个里程碑的 `vadd`，它的长度是 grid 不是录制，所以任何宽度的残差加都是它）。三条值得记：**93 的 RoPE 不需要三角函数**，题目签名把 `cos` 与 `sin` 当输入缓冲区传进来，前研的怀疑反过来了（需要三角函数的是 76，它的角度在 solve 内部算，本刀不取）；**74 的 gelu 是 `tanh` 近似而不是刀 15 的 `erf`**，宿主那侧因此新写了一个 `ref_tanh`，小参数走 `exp(y) − 1` 的级数而不是 `(e−1)/(e+1)`；**这是台账第一次承认「录制形状不是题目形状」**：这两题的维度是题目写死的，缩不了的不是 kernel 而是宿主参考实现（GPT-2 光权重就七百万个 `Float`），`problems.txt` 为此写了一段。十五个 kernel、零条新变异体（序列变异体矩阵 84 格长到 **92 格**、红集 72 长到 **80**，两条新序列四条全红），另有一条自轴负控（`rope_ref` 的 cos 与 sin 对调，只有 `llama` 红）。层 2 已在本机 3080 上跑通，126 个 kernel 与 85 道 leetgpu 题在台账里。层 2 的变异体 28 条。CI 侧从 2026-09-10 起是独立的 `tile.yml`（tile 路径触发，另有每日全量），按 `scripts/tile-golden/matrix.txt` round-robin 分成 `tile-golden-1` 到 `tile-golden-6` 六片，并集由 `tile-shards-complete` 兜住；**刀 21 量了两轮单价，结论是 kernel 之间的成本差是负载噪声（逐项相关 0.07，变异体是 0.96），所以那张表的顺序不再是杠杆**，见 §6.5。**2026-09-05 用户把目标从「覆盖 leetgpu 题目」改判成「覆盖 Tile IR 的每一个特性」，六条裁决与 T0 到 T15 的刀序记在 §2.4**：判据是层 2、view 族与 Debug 段挂起、第二本账 `scripts/tileir-features/features.txt` 逐操作码记「实现于哪一刀、覆盖到哪一层、豁免理由」并由 `check.py` 以 `bytecode.dawn` 的 `OP_` 表为期望集合两个方向对账（刀 T0 已落地：100 行、实现 63 条、未实现 26 条、挂起 9 条、结构性 2 条）。**刀 T1 已落地**：三角与浮点取余七条操作码（`sin` `cos` `tan` `sinh` `cosh` `atan2` `remf`，全都一个可选字段没有因而一个 flags 字节也不写），新族 `scripts/tile-gpu-diff/trig_diff.dawn` 在本机 3080 上逐 lane 对拍；两条设备实测：`remf` 是截断取余（C 的 `fmod`）不是 IEEE `remainder`，`atan2` 的操作数是分子在前（方言的操作数名字与它自己的散文相反）。台账实现 70 条、未实现 19 条。顺带解锁 leetgpu 61（86 / 97），**但 61 一条三角函数都不需要**：`cos` 与 `sin` 是输入缓冲区，与刀 21 在 93 上记的是同一个反转。**刀 T2 已落地**：形状与指针转换八条（`extract` / `cat` / `permute` / `join_tokens` / `get_num_tile_blocks` / `int_to_ptr` / `ptr_to_int` / `ptr_to_ptr`），五个新 kernel、一个新的层 2 对拍族 `shape_diff`、九条变异体，八条全部到层 3；顺手量出写入器的三个字节形状（`DenseI32ArrayAttr` 与 `ArrayAttr` 不同形、变长操作数的操作也写结果个数、`I64Attr` 是裸内联 varint），见 §6.7。 |**刀 T3 已落地**：其余六种标量类型（`i16` `i64` `tf32` `f8E4M3FN` `f8E5M2` `f8E8M0FNU`，**零新操作码**），本仓的标量类型从 7 种到 13 种；第三本账 `scripts/tileir-features/types.txt` 逐类型标签记「实现于哪一刀、覆盖到哪一层、豁免理由」，与 `features.txt` 共用一个解析器。五条设备与工具链实测写在 §6.6：三种 fp8 在 sm_86 **与 sm_89** 上都被 `tileiras` 拒（只有 sm_100 收，所以那三个 kernel 按 sm_100 汇编、层 2 具名豁免）、`ftof` 从 f64 直接进 f8E8M0FNU 会让 `tileiras` SIGILL（改绕 f32）、`ftof` 进 f8E8M0FNU 只收 `zero` 与 `positive_inf`、**tf32 有存储形态**（32 位槽低 13 位为零，设备逐位读回）、f64 到 tf32 是一次正确舍入而不是双舍入。**刀 T5 已落地**：`loop` 0x41 与 `break` 0x0A，唯一缺的区域形状（出口由区域内算出的条件决定）。公开面 `d_loop` / `d_loop2` 一段式，因为 `break` 可以待在 `loop` 体内嵌套的 `if` 里（Ops.td 的 `ParentOneOf`）；四个新 kernel 与新族 `scripts/tile-gpu-diff/loop_diff.dawn`，两个 kernel 的迭代轮数由数据决定并在设备上量出来（118 与 8）。层 2 那条变异体是本目录里唯一一条可能把设备挂住的，语料因此是设计出来的（取反后更早停，不是永不停），`tile-gpu-diff/run.sh` 另加 `device` 超时兜底。 **刀 T4 已落地**：属性域的其余取值（三种舍入、三种溢出、`unordered`、三个内存序与两个内存范围、`flush_to_zero`、`propagate_nan`、`for` 的 `unsignedCmp`、`atomic_rmw` 的 `addf`），**零新操作码**，八个 kernel 与新族 `attr_diff`，第四本账 `attrs.txt`（44 行，与前三本共用一个解析器）；三条设备实测把预研的分工推翻了两格：`flush_to_zero` 有判词（次正规在带与不带之间 512 条车道差 512 条）、`unsignedCmp` 的答案是一个迭代次数（0 对 32）、`approx` 与正确舍入的平方根差一个 f32 ulp；溢出与内存序确实没有设备判词，逐条具名豁免写在台账里。**刀 T6 已落地**：`assert` 0x05 / `assume` 0x06 / `print_tko` 0x55 与它们的四个属性标签，外加两种新判词形状。一是「这次 launch 应当失败」（assert 触发后 `cuCtxSynchronize` 答 CUresult 719，而且同进程内粘住，所以失败语料跑在自己的进程里）与「这次 launch 应当打印这些字节」（设备的 printf 走进程的标准输出，所以 `assert_diff.dawn` 把整份记录改走标准错误，标准输出剩下的恰好是设备放进去的，期望字节由宿主参考算出后逐字节比）。写入器侧最值钱的一条：**属性写不写标签的判据是 ODS 声明的类型是具体类型还是接口**，所以标签 5（String）在本仓「实现了、但从不发」。顺手补了刀 T4 一格语料的洞：`attr_ftz` 原来两种车道的结果都是次正规，冲结果一项就能解释全部差异，本刀加第三种车道（`2^-126 + k·2^-149`，和是正规数）让**操作数冲零**单独可见。 **刀 T7 已落地**：静态全局 `global` 0x31 与 `get_global` 0x2C，加 Global 段（id 6）。`global` 从不进指令流（写入器把模块的 GlobalOp 单独收集成一段），所以台账给它 `structural`，与 `entry` / `module` 同类；一条记录在 13.2 上是四个 varint（符号的字符串下标、初始值的 tile 类型下标、Constant 段下标、对齐），初始值本身走 Constant 段。三个新 kernel 与新族 `scripts/tile-gpu-diff/global_diff.dawn`，六条变异体（三条层 1 在 `tile-golden`，三条层 2 在 `tile-gpu-diff`）。两条实测写在 §6.9：**静态存储确实跨 launch 保值**（同一个模块连发两次 launch，第二次读到的是第一次写的，本机 3080 与宿主参考逐位对上），而 `symbol_visibility` 与 `constant` 是 **13.3 才有的记录字段**（枚举本身是 13.1，能写它的地方不是），所以 `visibility.public` / `visibility.private` / `unit.constant` 三行从 T7 改判给 T8，理由具名写在 `attrs.txt`。**刀 T15 已落地**：`OptimizationHints`（标签 11）与它包着的 `Dictionary`（标签 10），**零新操作码**，两个 kernel（`hint_entry` / `hint_memory`，都是 vadd 的体）与新族 `hint_diff`。这一族的判词与前面每一族都不同：hint 按定义不改答案，所以层 2 的 `device:` 写不出来，台账封在层 1 并具名豁免；能问设备的那一句是「带 hint 的 kernel 与不带的 `vadd` 答不答同一批字节」，答案是 3/3。三条实测：同一个属性在 entry 上带标签、在指令上不带（判据是 ODS 声明的是接口还是具体类型）；`tileiras` 对 hint 的**内容**是盲的（未知键 / 未知架构 / 越界值全部退出 0 且不打印，`-Wunsupported-hints` 默认关），只对**形状**不盲，四条层 1 变异体钉的就是形状；entry 的 hint 确实动 cubin 而 load / store 的 `latency` 一个字节也不动，`default` 是真 fallback 且被 `sm_xx` 盖住。 **刀 T8 已落地**：13.2 到 13.3 的版本墙，**零新操作码**，唯一的内容是把 `BYTECODE_MINOR` 挪一格，全部 162 个 `.tilebc` golden 因此重录一次（`.mlir` 一字节没动：四处会变的形状没有一处出现在文本里）。清单是从写入器重新枚举的而不是抄预研的：`Ops.td` 里每一条 13.3 的参数、`BytecodeWriter.cpp` 的两处手写分支、`BytecodeTypeCodeGen.cpp` 的类型统一位域，六处里四处会动（头的 minor 字节、`exp` 的内联 `rounding_mode`、`mmaf` 的 flags varint、Global 记录的两个 varint），两处对本仓恰好是空的（Producer 段没有属性可写；统一位域只对 view 族的三个类型生效，**等 T11 到 T13 解禁就不空了**）。三条实测写在 §6.11：162 个 kernel 的段长增量与从 `.mlir` 数出来的预测逐字相等；把这棵树的写入器改回 13.2 能逐字节复现 T7 那一代的全部 golden；**13.2 与 13.3 的 cubin 162 个逐字节相同**，所以版本墙不改设备答案。`fast_acc` 同样量了：写 1 只动一个字节，cubin 不变，所以它封在层 1 并具名豁免。 **刀 T10 已落地**：13.3 剩下的两条非 view 操作码 `alloca` 0x71 与 `mmaf_scaled` 0x72。`alloca` 在 sm_86 上一次通过并拿到层 2（三个新 kernel 与新族 `alloca_diff`，本机 3080 逐位对上），它的 flags 字**无条件存在**（唯一可选字段与操作同岁），而 `global` 位到不了 cubin（两次分配都设上只动一个字节、cubin 逐字节不变，与 `fast_acc` 同族），所以那一行封在层 1；`mmaf_scaled` 的操作数只有 fp8 与 fp4，没有宽格式可退，sm_86 / sm_89 拒 f8E4M3FN、**sm_90 拒 f8E8M0FNU**，只能按 sm_100 汇编，止步层 1。五条变异体（四条层 1、一条层 2 的 `alloca-aliased`），按大小做的变异体一条也没有，因为越界是未定义行为。顺手撞出一条语言限制：写出来的函数值最多八个参数，超出只在运行期报 `NoClassDefFoundError: dawn/rt/Fn12`（issue #87）。  **刀 T9 已落地**：13.3 的亚字节，两条操作码（`pack` 0x6F / `unpack` 0x70）与两个类型标签（`f4E2M1FN` 19 / `i4` 22），标量类型至此十五种全实现。三个 kernel（`dtype_i4` / `dtype_e2m1` / `pack_roundtrip`）与六条变异体（四条层 1、两条层 2）。四条实测写在 §6.12：`i4` 不在 `CudaTile_AnyInt` 里，所以 `ptr<i4>` 根本不成立、i4 也没有任何算术，一个 i4 kernel 的形状是被方言定死的七步；半字节的顺序（偶数 lane 在低半字节）由方言写在 tensor view 那一节而 `unpack` 铺 tile 用的是同一条，本机 3080 逐位验过；`pack` / `unpack` 的字节形状与 `bitcast` 逐字段同形（零属性零 flags），所以它们复用同一条 `Cast` 指令而渲染器与写入器一个新臂也没加；而 **`tileiras` 在 sm_86 与 sm_89 上拒的是 `f4E2M1FN` 这个类型本身而不是它的算术**，所以刀单预备的「把 fp4 位模式当整数搬」那条退路不成立，fp4 与三个 fp8 格式一样按 sm_100 汇编到层 1、层 2 具名豁免。 **收尾刀 TE 是 example 刀**（不加特性、不上设备，层 `-`）：`examples/projects/gpu_fake` 从一个 vadd 长成九个 kernel 的展柜，T2 形状、T3/T9 窄格式、T4 定向舍入、T5 数据决定的循环、T6 assert 与 print、T7 静态全局、T10 alloca、T15 hint 各一个，每个配一条 Tile IR 文本断言与一条假设备答案断言（答案由 `std/gpu` 的参考实现给，断言的是手算的数）。 **刀 TG 是收官后的第一笔尾款，它的结论与刀单预期相反**：`Gpu` 效果加了 `module_global`（`cuModuleGetGlobal_v2`），量出本机驱动对 `private` 全局与 public 全局一视同仁（都查得到、都读得回、都写得进，写完 launch 读到的是新值），链接那一侧同样问不出来（`cuLinkComplete` 对任何 cubin-only 链接都答 `CUDA_ERROR_NO_BINARY_FOR_GPU`，`ptxas` 出的普通 cubin 也一样），`constant` 位连 cubin 都进不去，所以那三行台账留在层 1，豁免从「没有 FFI 可问」换成「问过了两处，驱动都不区分」，实测见 §6.13。 **用户 2026-09-06 撤销了裁决 2（view 族暂排除）并立项 T11 到 T13；刀 T11 已落地**：静态 view 的四条操作码（`make_tensor_view` 0x43 / `make_partition_view` 0x42 / `load_view_tko` 0x3E / `store_view_tko` 0x66）、两个类型标签（`TensorViewType` 14 / `PartitionViewType` 15）与 `PaddingValue` 五值，全部到层 3。五个 kernel 与新族 `view_diff`，其中三个是刀 9 的 strided kernel 改用 view 写的、与指针梯子版共用同一份宿主参考，判词是逐位一致；七条变异体（三条层 1、四条层 2）。四条实测写在 §6.14：`sm_86` 收 view 族（方言里没有任何架构门，只能发出去看）、`PartitionViewType` 的 `padding_value` 是本仓第一个「类型的可选参数」因而位域与 13.2 内联标志两条路都写、五个 padding 值在本机 3080 上的位模式逐个量出来（`nan` 是 `0x7FC00000`）、以及步长为零的广播读没有 view 写法（`TensorViewType` 要求步长严格为正）。 **刀 T12 已落地**：view 族的动态一半，两条形状查询 `get_tensor_shape` 0x2F 与 `get_index_space_shape` 0x2D，加 `TensorViewType` 的 `?` 维（线上是 `ShapedType::kDynamic` 也就是 INT64_MIN）与 `make_tensor_view` 的两个变长操作数组，都到层 3。三个新 kernel 与新族 `dyn_diff`，它的用例单位不是 kernel 而是 **(kernel, 张量形状)**：三个动态 cubin 各跑两个形状，因为「一个 cubin 服务一个秩而不是一个张量」正是这一族要买的读数；`view_dyn_transpose` 是 `view_transpose` 的动态拼法，两个 cubin 在同一个进程里逐位相同（`twin=same`），与刀 T15 的 `agree=3/3` 是同一种判词。五条变异体（三条层 1、两条层 2），实测见 §6.15。 **刀 T13 已落地，view 族至此清零**：`make_gather_scatter_view` 0x73 / `make_strided_view` 0x74 / `atomic_red_view_tko` 0x75 三条操作码与 `GatherScatterViewType` 20 / `StridedViewType` 21 两个标签，全部到层 3；`features.txt` 与 `types.txt` 再没有一行 `deferred` 或 `unimplemented`，`attrs.txt` 只剩 `rmw.xchg` 一行（`view_atomic` 一口气跑九种原子模式，第十种被这条操作码点名拒绝）。五个 kernel 与新族 `gsview_diff`，其中三个与指针梯子版的 `conv1d` / `token_embed` / `histogram` 共用同一份宿主参考。四条实测写在 §6.16：13.3 才有的两个类型写**无条件**的统一位域（`partition_view` 的两条路是因为它在 13.1 就有了）、聚散视图是树上第一个下标不同型的操作（一维那位是**行号**不是格子下标，方言自己的测试树里一个正例都没有，这条读法是设备量出来的）、`atomic_red_view_tko` 是第一个什么都不答的内存操作因而八个 block 可以往一格里归约、以及 `addf` 配 bf16 的架构门逐档量过（sm_80/86/87 拒、sm_89/90/100 收，方言散文说的「Hopper 起」早了一代）。 **刀 TA 是双台账**：`scripts/tile-gpu-diff/run.sh` 加 `--toolchain <file>`，台账文件名由它推出来，`toolchain.txt` 与 `ledger.txt`（CI 唯一读的一对）一字未动、`gates.yml` 零改动；新族 `arch_diff` 跑那些本机 3080 汇编不出来的 kernel，低于门槛的具名 skip 进台账行。四个窄浮点类型与 `mmaf_scaled` 的 `architecture` 豁免就此退休，`attrs.txt` 的 bf16 那条也兑现了（新 kernel `view_atomic_bf16`）。**架构门逐档量下来改了前三把刀的记录：fp8 不是一堵墙是两堵**，sm_90 收 `f8E4M3FN` 与 `f8E5M2`、只有 `f8E8M0FNU` 与 `f4E2M1FN` 要 sm_100，所以两张台账各被两行类型引用，见 §6.17。**§5.3 记 R2（2026-10-01）：除 `vadd_ref` / `sum_ref` 外的参考实现迁出 `std/gpu`，进源码包 `packages/tileref`**，`std/gpu` 公开函数 221 → 52，内嵌 std 708 KB → 528 KB，`tileref` 不得依赖 `tileir` 由 `leetgpu-diff/check.py` 机检。**刀 T16 已落地**：13.4 的 `insert` 0x76 与 `fpowi` 0x79 到层 3；`fpowi` 在 f64 上是逐位档，但对的是「右到左二进制幂、负指数最后取倒数」这个算法而不是正确舍入的幂（§6.19）。**刀 T17 已落地**：不加 opcode，写 13.4 给旧 opcode 的三处新形状与 `rmw.xchg`：`loop` 里的 `return`（设备答 `74r,100b,1r,100r`），`ftoi` 的 `saturating`（本机不带修饰的 `ftoi` 也钳位，只有 NaN 格不同），`ftof` 的逐对舍入表（360 格逐格问过汇编器，与 verifier 全同，另有 19 格 verifier 收而代码生成失败）；`tile.yml` 分到七片（§6.20）。 |
| [tileinterp-design.md](tileinterp-design.md) | current | Tile IR 宿主解释器 I1（2026-10-20 裁决）：解释降级后的 `lower.Kernel`、子集 A（f64 与整数）、网格顺序执行与 view/mask/padding 模型、UB 检查默认开、未实现指令按名拒绝；CI 用 tile-gpu-diff 的语料与判词对 tileref（`scripts/tileinterp-diff`），覆盖数与负控；推翻 tile-backend-design §1 非目标第 5 行并改写 D4；不做原子、栅栏、竞争检测与 C 档。 |

## 调研

| 文档 | 说明 |
|---|---|
| [seq6-research.md](seq6-research.md) | 字符串/序列性能，`Cursor` 的由来。CONTRIBUTING 拿它当「调研推翻原前提也是成果」的范例。 |
| [equality-survey.md](equality-survey.md) | 七门语言怎么设计相等。结论已由 trait v2 兑现（`==` 走 `Eq` bound）。 |
| [collections-dejava-research.md](collections-dejava-research.md) | 集合去 Java 化的 A/B/C 三案，推荐 C。**已落地**（S3，2026-07-27）：三个容器都是纯 Dawn。 |
| [llvm-backend-research.md](llvm-backend-research.md) | 第二后端**的调研**，读作历史——那个后端已经建成并自举了（native，Core IR → C，`scripts/native-fixpoint.sh` 验 B==C）。现状与计划看 [native-backend-plan.md](native-backend-plan.md)。 |

## 历史：里程碑与自举过程

[history.md](history.md)（**current**，从第一个提交到今天的时间线，英文正本；末尾「Decisions that were reversed」表列出早期决定里已被推翻的条目）·
[history.zh-CN.md](history.zh-CN.md)（上面那篇的中文译本）·
[design.md](design.md)（早期设计决定，M0–M7 的决策记录；**「实现语言 = Kotlin」等条目已过期**，见 history.md 的被推翻决定表）·
[design.en.md](design.en.md)（上面那篇的英文译本，中文是正本）·
[selfhost-gaps.md](selfhost-gaps.md) ·
[selfhost-ast.md](selfhost-ast.md) ·
[selfhost-checker.md](selfhost-checker.md) ·
[selfhost-codegen.md](selfhost-codegen.md) ·
[m6.md](history/m6.md) ·
[m6-retro.md](history/m6-retro.md) ·
[m7-progress.md](history/m7-progress.md) ·
[m8-selfhost-only.md](history/m8-selfhost-only.md)（淘汰 Kotlin 实现的决策与落地）

增量引擎 opt-in 切片（2026-09-27 拆除，理由见 [incremental-semantics-removal.md](incremental-semantics-removal.md)，
最后一版树在 tag `incremental-slice-final`）：
[incremental-semantics-design.md](history/incremental-semantics-design.md)（七期设计与进度）·
[第2期报告](history/incremental-semantics-p2-report.md) ·
[session-body-replay-design.md](history/session-body-replay-design.md) ·
[generic-dictionary-admission-design.md](history/generic-dictionary-admission-design.md) ·
[source-equality-oracle-design.md](history/source-equality-oracle-design.md) ·
[real-edit-matrix-design.md](history/real-edit-matrix-design.md) ·
[body-diag-guard-design.md](history/body-diag-guard-design.md)

observe 机制（2026-11 拆除，理由见 [observe-removal.md](observe-removal.md)，最后一版树在 tag `provenance-final`）：
[effect-provenance-design.md](history/effect-provenance-design.md)（效果来源提案与 W1/W2/W3-R 实施记录）

这一层全部 historical。指向 `compiler/` 的链接已改为 `kotlin-final` tag 上的
GitHub URL——那套实现不在 main。

---

## DOC-10 的三件事：都已落地

1. ✅ 分类索引（本文）。
2. ✅ 每篇自带状态——**换了形状落地**：不是 YAML front matter（站点渲染器会把它当正文
   印出来），而是 H1 下面一行 `> 状态：…`，由 `scripts/doc-check.py` 的 status 检查强制。
   「适用版本」只有 spec.md 需要，它带 `<!-- doc-check: version -->` 标记，版本号从
   `selfhost/src/version.dawn` 读，不由人抄。
3. ✅ 里程碑记录已在 `docs/history/`（m6 / m6-retro / m7-progress / m8-selfhost-only）。

一条经验留在这儿：**状态行会烂，而且是成批地烂**——写文档的人落地后改正文、很少回头
改文件头那一行。2026-08-04 全目录过了一遍，改掉的多数不是「写错了」，是「写对过」。
所以凡是能交给机器的都交出去了（篇数、索引覆盖、状态行的存在、版本号），
剩下「状态行说的是不是真话」没有机器能判，只能靠下一次人工复核。

---

## 这些文档是被检查的（TEST-04）

`scripts/doc-check.py`（CI 门禁「documentation checks」）检查这些：

- **状态**：每篇 `docs/` 下的文档在开头 12 行内有一行 `> 状态：…`（三档 + proposed，见上；
  英文文档写 `> Status: …`）。
  只查这一行**在不在**，查不了它**是不是真的**——假装能查会比这个缺口更糟。
- **链接**：每条相对链接指向真实存在的文件。
- **锚点**：每个 `#片段`（同文件与跨文件都算）对得上目标文档里的某个标题。
- **章节**：每个写明了目标文档的 `§N` 交叉引用，对得上那份文档里一个编号标题。
- **版本**：每处关于**当前工具链版本**的断言等于 `selfhost/src/version.dawn`。
- **篇数与覆盖**：本文开头那个「N 篇文档」等于 `docs/` 的真实篇数，且**每篇都被本文链到**。
  新写一份文档不进索引，门禁就红。
- **代码块**：每个标注为 ```` ```dawn run ```` / ```` ```dawn compile ```` 的块真的编得过、跑得起来。
- **围栏**：教程里每个 ```` ```dawn ```` 块标明自己是三种中的哪一种，每处豁免写明理由。
- **站点程序**：网站发布的每个整程序跑得起来，且输出与旁边记着的那份逐字节相同
  （`site/pages/` 与 `site/play-ui/samples/`，`*.dawn` 对 `*.out`）。
- **译本**：每篇译文登记了它所译原文的摘要，该摘要仍是原文当前的，且两边的代码围栏一一对齐。

块检查是 opt-in 的：规范里多数示例是片段（一个类型声明、三行 match），
逼它们都变成整模块会毁掉行文。**正确性重要的示例请自己标上** `run` 或 `compile`。

- [GPU N1a：F16 输入、F32 累加 GEMM](gpu-n1a-f16-gemm-design.md)
- [GPU N1b：F32 输入、F32 累加 GEMM](gpu-n1b-f32-gemm-design.md)
- [GPU N2：GEMM 计划实证对账与 N4 split-K 判据（已测量）](gpu-n2-gemm-plan-design.md)
- [GPU N3：residual + RMSNorm 数值 oracle 提案（historical）](gpu-residual-rmsnorm-oracle-design.md)
- [GPU N3：RMSNorm 核与三卡数值及性能契约](gpu-n3-rmsnorm-design.md)
- [GPU N4：混合精度行 Softmax 与因果掩码 Softmax 核与三卡契约](gpu-n4-softmax-design.md)
- [GPU N5：混合精度 RoPE 旋转位置编码核（Half-Split 与 Interleaved）与三卡契约](gpu-n5-rope-design.md)
- [GPU N6：混合精度 SwiGLU 门控激活核（双缓冲与打包 `[M, 2*D]`）与三卡契约](gpu-n6-swiglu-design.md)
- [GPU N7：生产级 GQA/MQA FlashAttention 核与三卡契约](gpu-n7-gqa-flash-attn-design.md)
- [GPU N8：FlashDecoding / Split-KV GQA Decode Attention 核与三卡契约](gpu-n8-split-kv-decode-design.md)
- [GPU N9：融合在线交叉熵损失（Fused Online Cross-Entropy Loss）核与三卡契约](gpu-n9-cross-entropy-design.md)
- [GPU N10：LayerNorm 与 Fused Residual+LayerNorm 核与三卡契约](gpu-n10-layernorm-design.md)
- [GPU N11：PagedAttention 分页 Split-KV GQA Decode 核与三卡契约](gpu-n11-paged-attn-design.md)
- [GPU N12：FP8（`E4M3`）Block-Scaled Tensor Core GEMM 核与三卡契约](gpu-n12-fp8-gemm-design.md)
- [`packages/safetensors` 纯 Dawn 流式读写包设计](safetensors-design.md)
- [`packages/llm` 纯 Dawn 大语言模型前端与参考推理编排设计](llm-engine-design.md)
