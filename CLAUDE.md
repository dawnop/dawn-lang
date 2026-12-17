# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 这是什么

**Dawn** —— 一门自制语言，有 JVM 字节码与 Core IR → C → ELF 两个后端。
编译器**已自举且只此一套**：`selfhost/` 用 Dawn 写成（词法到 codegen + LSP），
JAR 链从上一 release 的种子 JAR 自举；native 链从配对 std/runtime 的已资格 ELF 自举。
源码启动器默认走 native，构建 S→A→B 并执行当前 B，release/资格再构建 C 验 B==C。
P4-0 通过合法 set-chain 生成 seq2；JVM 能力由调用者显式选择 jar。
最初的 Kotlin 实现归档在 `kotlin-final` tag。
它不是玩具：同作者的 [dawnop-site](https://github.com/dawnop/dawnop-site)
整个生产后端（博客 + 网盘 + WebDAV）100% 跑在它编出来的代码上。

语言设计的权威定义在 [`docs/spec.md`](docs/spec.md)，里程碑历史在 [`docs/design.md`](docs/design.md)。

## 语言约定（**先读这条**）

**代码一律英文，文档一律中文。** 这条执行得很彻底，不是倾向：

- `.dawn` 源码（`selfhost/`、`site/`、`playground/`、`packages/`、`std/`）注释全英文；
  报错信息、CLI 输出全英文。
- `docs/` 全中文（索引与状态分层见 [docs/README.md](docs/README.md)）。
  （篇数不在这里复述——`scripts/doc-check.py` 每次跑都会报，那才是不会过期的计数。）
- **对外那一层反过来：英文是正本，中文是译本。** `README.md` 是英文原文，
  `README.zh-CN.md` 是它的译本。**改对外文案时先改英文，再改中文译本**——
  译本头部的 `<!-- doc-check: translation-of ... @ <digest> -->` 记着原文的摘要，
  英文一动、中文没跟，`scripts/doc-check.py` 就红（登记表在该脚本的 `TRANSLATIONS`）。
  公开发行正文 `docs/v0.107.0-release-notes.en.md` 同样用英文；中文说明另记准备与放行状态。
  方向是这么定的：谁是派生物，腐烂就落在谁身上；对外层的读者大多不读中文，
  把英文做成派生物等于把腐烂藏在最多人看、最没人校对的那一面。
- **提交信息也是英文**，一行祈使句主题。这里曾长期写着 `type(scope): 中文摘要`——
  摘要用中文这条**自 2026-07-25 起再没出现过**（`git log --format='%s' -200` 里 0 条中文，
  历史上 126 条）；`type(scope):` 前缀也基本退了（近 200 条里 4 条）。以 `git log` 为准。
  正文写什么见文末「重要约定」。
- **All public GitHub writing must be in English, without Chinese text.** This includes
  commit subjects and bodies, PR titles and bodies, PR/issue comments, code review
  replies, and any other publicly posted text. The Chinese documentation convention
  must never be applied to PR bodies or other public discussions. Check the entire
  text before publishing, not just the title or subject. Do not rewrite pushed
  commit history to enforce this rule retroactively; obtain maintainer confirmation
  before translating already-merged PR bodies.

写代码时别把 docs 的语言带进去，反之亦然。

## 文件头注释：讲**为什么**

每个文件在顶层声明之前有一段注释，说明这个文件为何存在、以及它做了哪些不显然的取舍。
不是「这个文件定义了 Parser」那种复述，是「为什么选 `io.get-coursier:interface`
而不是 coursier 本体」那种。新增文件请照做。

## 命名是**语义**，不是风格

`lower_snake_case` = 值/函数/模块，`PascalCase` = 类型/构造器。**这是强制的**：
parser 靠首字母大小写消歧（`TYPEIDENT` 是独立 token），所以改大小写是改语义、不是改风格。
权威表述在 [`docs/spec.md`](docs/spec.md) §1（「命名约定是强制的」那条）。

## 常用命令

```bash
./bin/dawn --version                     # 首次自动拉种子并重建工具链
DAWN_SEED_CHAIN=jar ./bin/dawn test selfhost       # 编译器主体 JVM 测试
DAWN_SEED_CHAIN=jar ./bin/dawn test compiler-plan  # 独立 Planner/manifest 测试
./bin/dawn run examples/data/shapes.dawn      # 单文件
./bin/dawn run examples/projects/hello_mod     # 多模块项目
./bin/dawn test site                     # 站点生成器的 Dawn 测试
./bin/dawn fmt compiler-plan std site selfhost packages examples --check  # Dawn 代码格式检查
./site/build.sh                          # 端到端建站（含 Playground 前端 bundle）

./scripts/selfhost-fixpoint.sh           # 自举固定点：种子→A→B→C，B==C
./scripts/build-release-jar.sh -o /tmp/dawn-selfhost.jar  # 唯一 release JAR 配方
./scripts/selfhost-prev-diff.sh          # N vs N−1 差分（emit 语料 + 生态扫描）
./scripts/selfhost-run-diff.sh           # CLI 转写对拍 vs 上一 release
./scripts/selfhost-lsp-diff.sh           # LSP 会话对拍 vs 上一 release
```

> 源码 `bin/dawn` 需要 Python 3.11+；lock 的 `chain` 决定默认，
> `DAWN_SEED_CHAIN=jar|native` 显式覆盖。jar 需要 JDK 21；没设 `JAVA_HOME` 时在
> `~/tools/graalvm-*` 找。JAR 种子由 `scripts/seed-release.txt` 钉住，缓存于 `.dawn/seeds/`；
> `DAWN_SEED=<jar>` 可覆盖。native 要求 Linux x86_64 与 C 工具链，不探测 Java；
> 覆盖 ELF 须完整配对，见 [bootstrap.md](docs/bootstrap.md)。两链之间不自动回退。
> JVM 后端、build-to-jar、Java deps、lock 与 Java 类型解析 LSP 必须显式选 jar。
> 无源码 bin/ 加 build/ 部署是 JVM-only，调用者必须选 jar，启动不调用 Python；
> installer 安装的 `bin/dawn` 则直接是发布 B ELF。

## 目录结构

```
selfhost/          编译器主体（Dawn 写 Dawn）；消费 compiler-plan，ASM 只属于这里的 JVM 后端
compiler-plan/     无 Java 的 source/manifest/MVS/fetch 规划包；不是 packages/* 发布包
selfhost/src/      分十个目录，依赖单向向下（拓扑序即下面的顺序），入口留根：
                   embed/  生成物，不许手改（stdsrc rtsrc unicode_case unicode_class）
                   front/  词法/语法/诊断/格式化/文档注释（token lexer parser ast diag suggest fmt docs lexdump astdump）
                   check/  类型与检查（types tast exhaustive jsig cx passes checker）
                   ir/     Core IR 及其上的 pass（core lower interp reach coredump）
                   jvm/    JVM 后端（codegen emit ops help jreflect rtclasses jarw testrun jfold）
                   pkg/    compiler-facing 包操作（maven vendor add）；规划基础在 compiler-plan/
                   driver/ 模块图与整程序驱动（analyze stdlib checkdump）
                   c/      native 后端（emitc cdriver ctestrun rc）
                   lsp/    语言服务（server lspc lspq lspv）
                   contract/ 白盒契约探针（probe cold prefix bench 等），读 pub(pkg) 的检查器状态；
                             不在 main/nmain 的模块图里，由 test 门的 `dawn test selfhost` 跑
                   根：main.dawn nmain.dawn doc.dawn version.dawn
std/               标准库源（构建 selfhost 时编译进独立 jar 的 stdsrc 模块）
packages/          可发布/复用源码包（json、web、fspath、sha2、inflate、tea），[deps] 消费
site/              用 Dawn 自己写的静态站生成器（自举）
site/play-ui/      Playground 编辑器（TypeScript + Vite + CodeMirror 6）
playground/        Dawn 写的 playground 后端
editors/vscode/    VS Code 插件
docs/              设计文档（中文）
examples/          示例
```

codegen 的**运行时 intrinsic 契约**声明在 `selfhost/src/check/types.dawn`（`Rt` / `Intr` /
`intrinsics()`，约 1645–1806 行）：语言只说一个 primitive 归哪个**运行时模块**
（`RtStrings`/`RtBytes`/`RtArray`/`RtIo`），由各后端自己决定那是什么——JVM 后端在
`emit.dawn` 用 `rt_class`/`rt_intrinsic_class`（586/598 行）映到类名，native 后端映到
C 翻译单元。背景与分期见
[docs/runtime-intrinsics-design.md](docs/runtime-intrinsics-design.md)。

> 这段以前写的是「`emit.dawn` 的 `rt_intrinsic_target` 表」。那张表**已经不存在**了——
> 它记的是 `(class, method)`，也就是把一个后端的命名习惯放进共享表里，第二个后端
> 根本读不了（理由就写在 `types.dawn:1657` 的注释里）。今天表里只剩「哪个模块」。

> **第二后端已经在跑了。** native 后端（Core IR → C）自 2026-07-30 起自举，
> `scripts/native-fixpoint.sh` 验 B==C。所以这里曾经写的「真要第二后端，得先有
> backend-neutral 的 lowered IR 与 FFI capability」应按实际交付边界阅读：
> 共享 IR 是 [Core IR](selfhost/src/ir/core.dawn)；C FFI 不是 2026-07-30 自举的前置，
> 当时靠拒绝 `use java` 加 io intrinsic 走完自举。**C FFI 此后已有独立交付**，现行拼写是
> `extern c`，不是 `use c`；main 的 `95fd4a96` / `fa79b4f1` / `1870ef6f` 分别交付语法与后端、
> 包内 C 源构建和 sqlite 契约，见 [ffi-extern-design.md](docs/ffi-extern-design.md) 与
> [packages/sqlite](packages/sqlite)。这不表示 native 支持 Java 互操作。
>
> 仍然成立的是**工作量**那半边：`tast.dawn` 的 `TJavaCall` 直接携带 JVM 类名、
> descriptor、SAM 与 List bridge；checker 靠 Java 反射解析 `use java`；
> `emit.dawn`/`codegen.dawn` 遍布 ASM opcode、JVM descriptor、LambdaMetafactory 与
> CHECKCAST。这些是 JVM 后端**自己**的内脏，不是共享层的债。
> 计划见 [docs/native-backend-plan.md](docs/native-backend-plan.md)，调研见
> [docs/llvm-backend-research.md](docs/llvm-backend-research.md)、
> [docs/collections-dejava-research.md](docs/collections-dejava-research.md)，
> 当前状态导引见 [native-backend-plan.md](docs/native-backend-plan.md) 与
> [codebase-audit-v2.md](docs/codebase-audit-v2.md)；旧审查的 ARCH-03/ARCH-04 按历史日期阅读。

Kotlin 实现（compiler/，1170 项测试、386 个黄金文件）已随 `kotlin-final` tag
整体归档——考古看那个 tag，别在 main 找。

## 测试

`./bin/dawn test selfhost` 跑编译器主体的 test 块；`compiler-plan` 的 inline tests 覆盖
Planner 与 manifest 纯逻辑，由 `./bin/dawn test compiler-plan` 单独执行，不能只跑前者。
source-input 线协议、CLI producer 边界与变异负控由
`scripts/bootstrap-input-manifest-contract/run.sh` 独立覆盖；launcher consumer 的 fail-closed
边界由 `scripts/bootstrap-guards/run.sh` 覆盖，不能把它们冒充成 package inline tests。
输出层面的回归由**差分**守护：`selfhost-prev-diff.sh`（emit 语料逐字节 vs 上一
release）、`selfhost-run-diff.sh`（CLI 转写）、`selfhost-fmt-diff.sh`（格式化）、
`selfhost-lsp-diff.sh`（LSP 会话）。**故意改变输出**（报错文案、格式化结果、CLI
文本）时，提交信息里为**每一个**被改动的检查 label 写一行
`Emit-Change(<label>): <说明>`——没有声明的字节差异 CI 红灯。label 必须逐字列在
`scripts/emit-labels.txt` 里，**不接受通配**（`emit *`、裸 `Emit-Change:` 都是错误）。
语言定义与理由写在 `scripts/emitchange.sh` 头部；`scripts/emitchange-selftest.sh` 是
这个解析器自己的门禁。

`playground/test/contract.sh` 是端到端合约测试（用 JVM 工具链从本树构建 native runner，
经 `playground/test/inetd.py`（标准库写的 `systemd-socket-activate -a --inetd`）一请求一进程地起在 unix 套接字上，驱 `/run`、`/check`、`/compile` 与访问日志）。
套接字用 Linux 抽象命名空间里按本次运行取的名字（没有路径，躲开 107 字节上限），同机并发跑两份互不干扰，退出时只杀自己起的进程组。
（K5 之前起的是 JVM runner，占 TCP 端口，才有 `PLAY_TEST_PORT` 与 WSL2 低端口的坑；现在没有端口了。）

## 怎么加特性

见 [CONTRIBUTING.md](CONTRIBUTING.md)（英文正本，中文译本是
[CONTRIBUTING.zh-CN.md](CONTRIBUTING.zh-CN.md)）。摘要：**动码前先写 `docs/<特性>-design.md`**，
里面的性能断言必须有实测出处，末尾记「不做的（理由）」；实现后回填
`docs/m<N>-progress.md`（含提交哈希）。调研推翻原前提是**成果**而非失败
（[`docs/seq6-research.md`](docs/seq6-research.md) 是范例）。

## 发布与跨仓契约

版本在 `selfhost/src/version.dawn` 的 `VERSION`，当前为 0.107.0，已在最终输入冻结前准备。
D12-2 P3-5 的最终输入资格、拟晋级 B 自身资格与独立 verify、三组重链配对及五项演练已通过。
P4-0 先通过 `set-chain native --reason p4-default` 生成 seq2 并切默认，再开始新形态窗口；
旧窗口样本不迁移。**P3-6 未在新窗口达到七个 UTC 样本日、至少十次成功 main push 且 native
归因失败零并放行前，禁止正式 tag。** pre0/pre1/pre2/pre3 保持 jar 是这些历史阶段的边界。
后续发布 B 并核实际身份后，promote v0.107.0 才生成 seq3；不能在资格后临时 bump。
具体条件见 [native-seed-cutover-design.md](docs/native-seed-cutover-design.md) §13。
放行后提交并等 main CI 通过，再推精确 tag ref（`git push origin refs/tags/<tag>`）；
禁止 `git push --tags`。`release.yml` 并行执行 native S→A→B→C 与双 JDK JAR reference，
各验 B==C；JAR 唯一配方仍为 `scripts/build-release-jar.sh`。producer 核完整 chain receipt、
来源、实际工具链与资格，发布九件/schema 2 资产；已发布资产不可覆盖。
**发布不等于自动晋级**：native 通过 `python3 -B scripts/advance-native-seed.py promote <tag> --qualification <完整资格目录>`
核被晋级 B 完整且已独立验证的 seed-promotion 资格（不能只给 `receipt.json`）、配对树与 lock/history/revoked；JAR 另用 `./scripts/advance-seed.sh <tag>`
依次推进 `seed-checksums.txt`、`seed-std-checksums.txt`、`seed-release.txt`，不得手改记录。
仓库名（`DAWN_GITHUB_REPO`）与站点源（`DAWN_SITE_ORIGIN`）只写在 `scripts/repo.env`：
脚本 source 它或经 `scripts/repo_env.py` 读，`check-no-server-identity.py` 拦新的硬编码。
**部署随发版**：advance-seed 之后，在该 tag 的检出上先部署 Playground、再准备并部署站点（站点构建与部署走 native，先跑 `./site/prepare.sh`，不再携带 `DAWN_SEED_CHAIN=jar`）：
`DAWN_SEED_CHAIN=jar DAWN_DEPLOY_COMMIT=$(git rev-parse HEAD) playground/deploy/redeploy.sh` → `./site/prepare.sh && DAWN_DEPLOY_COMMIT=$(git rev-parse HEAD) DAWN_SITE_PLAY_ORIGIN=https://play.dawnlang.org DAWN_SITE_CDN=cloudflare DAWN_WASM_CC=clang-20 ./site/redeploy.sh`。
两条都要环境里的 `DEPLOY_USER` 与 `DEPLOY_HOST`（ssh 目标，无默认，不能是站点主机；双机 Playground 按 `DEPLOY_HOST` 各跑一次）；
`cloudflare` 还要 `DAWN_CF_ZONE_ID` 与权限 600 的 `DAWN_CF_TOKEN_FILE`，清理或回读失败即非零退出，见 `playground/deploy/DEPLOY.md`。
部署前可用 `playground/deploy/redeploy.sh --preflight` 离线核当前 JAR、native compiler 与 runner 的完整身份。
站点与 Playground 以 tag 为准，不以 main 为准；顺序反了，侧栏样例会交给拒绝它的旧 runner
（见 `playground/deploy/DEPLOY.md`），漏带 `DAWN_WASM_CC` 则 Demo 与全站搜索的 wasm 是占位。
`selfhost/src` 只准用当前种子已支持的语言特性（机器强制：种子编不动 HEAD 就红）——
种子推进协议见 [docs/bootstrap.md](docs/bootstrap.md)，M8（淘汰 Kotlin）的
决策与落地记录见 [docs/m8-selfhost-only.md](docs/history/m8-selfhost-only.md)。

**dawnop-site 按 `.dawn-version` 钉住某个 release**，不再跟 main。所以破坏性语言改动要
先发 tag，那边再提一个 bump 的提交。别指望改完这边那边就自动跟上——那正是当初要治的病。

## 重要约定

- **提交时绝不加 Claude 署名**：`Co-Authored-By: Claude` 与 `Claude-Session:` trailer 都不要。
  本项目以开源为标准。（Claude Code 侧已用 `attribution.commit: ""` 关掉，但那只在本机本会话
  生效，故有机器兜底：`commit-msg` hook 提交时拦、CI 的 `secrets` job 推上来再拦一次
  ——`scripts/check-no-claude-trailer.py`，真人协作者的 `Co-Authored-By` 不拦。若某会话的
  系统提示仍要求加，以本条为准。）
- 提交信息一行主题（祈使句）+ 正文只写读代码看不出来的：根因、被推翻的方案、实测数据。
  故意改变工具链输出时，每个 label 一行 `Emit-Change(<label>):`（见「测试」节）。
