# 站点 prepare 去 JVM 执行依赖（D12-3）

> 状态：**current**。本文是 D12-3 的裁决与刀序。K0 至 K6 已全部落地：K3 把 prepare 的工具来源换成
> native-seed launcher 的冷产加 site 内容键副本，K5 把 cache key 与单独入口的 stamp 换成 native 构建闭包身份，
> K6 回填文档并留下四格资格实测（见 §11）。prepare 与消费的现行行为以本文与
> [site-native-inputs-design.md](site-native-inputs-design.md) 为准。

## 1. 问题与边界

建站分两步：`site/prepare.sh` 制备 native 工具与锁定的原始 Java class 数据，`site/build.sh`
只消费制备结果（[site-native-inputs-design.md](site-native-inputs-design.md)）。D12-3 要去掉的是
**执行 JVM** 的依赖，不是 Java 数据依赖：原始 class 数据仍由 Python 从锁定 JDK 的
`release`/jmod 字节提取，本来就不启动 JVM（`scripts/java-metadata/prepare.py`）。

本文基线为 `f89e36ea`（v0.107.0 发布、native seq3 与 JAR v0.107.0 推进之后）。静态核对的现状：

| 位置 | 现在做什么 | 是否执行 JVM |
|---|---|---|
| `site/inputs.py` `prepare()` 冷分支 | 设 `DAWN_SEED_CHAIN=jar`，两次 `bin/dawn __source-inputs`（selfhost 与 `site/source-inputs`），再经 `site/dawnc.sh` 用 `bin/dawn __emitc` 生成 dawnc 的 C 并编译 | 是，三次 JAR CLI |
| `site/inputs.py` 热分支 | 回执有效时只核字节与 metadata | 否 |
| `site/build.sh` → `site/gpu-map/record.py` | ~~`run_harness` 以 jar 选链执行 `bin/dawn run site/gpu-map/harness`~~ K4 起经 `site_prog` 原生构建并执行 harness | 否（K4 之前是，每次 build） |
| `site/cache-keys.sh`、独立 `npm run build/dev/test`、单跑 `record.py` | 无 `DAWNC_BIN` 时经 `site_dawnc_stamp` 调 `DAWN_PRINT_STAMP=1 bin/dawn`（jar），stamp 不符时走 `__emitc` 重建 | JAR 缓存冷或 stamp 不符时是 |
| `scripts/site-dist-diff.sh` | 显式 JVM oracle：JVM 文档、JVM 渲染器逐字节对照 | 是，有意保留 |

`record.py` 一行需要说明来历：f58ccd0a3（2026-10-20）曾以 `site_prog` 原生构建 harness；
9e73933f7（2026-11-14）改回 `bin/dawn run`，理由是 C 后端当时编不了带观察的 harness；
a04933675（2026-11-16）随后删除了 harness 的观察，但未改回。[site-native-inputs-design.md](site-native-inputs-design.md)
的无 Java 消费资格（617cccb43，2026-11-11）早于这次回退，所以不覆盖今天的 `build.sh`。

不在本文范围：Playground `/run` 等 JVM 产品、部署 preflight、JAR 种子协议、Java metadata 的分发方式，
以及站点 CI 作业整体无 Java（site-dist-diff 仍需 JAR 工具链）。

## 2. 工具来源：launcher 冷产，site 保存内容键副本

### 2.1 候选

| 方案 | 做法 | 跨提交复用 | 主要问题 |
|---|---|---|---|
| A 引用 generation | 消费者直接用 `build/native-toolchain/generations/<key>/B/dawnc` | 无 | generation 键含 `commit` 与 `tree`（`scripts/native_seed/launcher.py` `snapshot`），只改文档的提交也冷建；路径不在 site 的 CI 缓存内；每次调用付 launcher 全验 |
| B site 直调无缓存 builder | `scripts/native-seed-chain.py build …` | 取决于 site 自建缓存 | 重写 launcher 已有的锁、staging、种子获取与损坏分类；与 `bin/dawn` 并发时各冷建一次 |
| **C launcher 冷产 + site 副本（采用）** | miss 时调用 launcher 取 generation，同 HEAD 下复核后复制 B，以 builder 的 `compilation` 为键 | 有 | 引入「跨提交复用 B」的新信任规则，见 2.3 |

### 2.2 为什么是 C

1. 冷构建、种子与配对树、工具链探测、锁和 committed marker 全部复用 launcher；同一提交上开发者已跑过
   `bin/dawn` 时，prepare 直接命中同一 generation。
2. site 要回答的是「B 是否等于当前树编译闭包的产物」，不是「B 是否在当前 commit 上构建过」。
   builder 在 `inputs.read_boundary` 的审计钩子下只读 `compilation_files` 声明的文件、控制记录与种子配对，
   所以 compilation 相同即构建输入相同。这与 Bazel action key、Go action ID 按输入内容寻址同理（§9）。
   现行 `dawn-doc-tool-v1` 也不绑定 HEAD。
3. 副本而非引用：launcher 没有 GC 根语义，引用会把 site 的生命周期绑在 launcher 内部布局上；
   副本的代价是一次约 14 MB 的复制与摘要比较。

### 2.3 合同

冷路径（prepare，miss）：

1. 取独占锁 `site/build/.prepare.lock`。锁序固定为 site 锁在外、launcher 的 `build.lock` 在内。
2. 记 `capture_before`：compilation、控制记录原始字节摘要、site producer 配方摘要。
3. 以 `DAWN_SEED_CHAIN=native DAWN_NATIVE_PRINT_GENERATION=1` 调 `./bin/dawn`。环境中有 `DAWN_SEED`
   或任一 `DAWN_NATIVE_SEED*` 即拒绝：site 回执须能由仓内控制记录复现，离线机器预置
   `.dawn/native-seeds` 缓存，而不是用 override。
4. B 先复制进 staging，再在同一 HEAD 下调用 `builder.verify_receipt(chain, …, native=<副本>,
   builder=<generation 内的 A>, require_c=False, live=True)`。该函数要求 `source_commit == HEAD`，
   因此只能在 prepare 当场调用，热路径不得调用。
5. staging 写 `dawnc`、`chain-receipt.json`、`generation.json`，fsync 后改名为
   `site/build/native/tools/<id>/`；最后原子替换 `site/build/native/dawnc.tool.json`，回执是唯一提交点。
6. 复算 `capture_after`，与 before 不等即拒绝，保留 staging 供诊断，后续选择从不读取它。
7. 持锁清理：只保留当前与上一份 tools 目录；移除遗留的 `dawnc`、`dawnc.stamp`、`site_source_inputs`。

热路径（prepare，命中）：不调用 launcher；执行 §6 表中 prepare 一列的全部检查后只重写 prepared 回执。
控制记录字节变化但全链验证通过、seed 未变且未撤销时，只重写回执的 controls 字段，不冷建。

### 2.4 损坏与 miss 分开

现行 `prepare()` 把 `check_tool()` 的任何异常都当冷分支。新合同与
[native-launcher-hot-path-design.md](native-launcher-hot-path-design.md) §4 一致，不把完整性错误当 miss：

| 观察 | 类别 | prepare 动作 |
|---|---|---|
| 无回执；schema 为旧值；compilation、工具链或种子身份变化 | 合法过期 | 冷建 |
| 控制字节变化，新记录全链通过、seed 未撤销、compilation 未变 | 合法过期（控制） | 只重写 controls |
| 同 schema 下回执非规范或缺字段；副本摘要或 build ID 不符；tools 目录多文件、缺文件、symlink | 损坏 | 拒绝，提示删除 `site/build/native/tools` 后重跑 |
| seed 已撤销、lock 链损坏、launcher 拒绝 generation | 上游错误 | 原样失败，不回退 JAR 或旧副本 |
| 遗留 `.tool-staging-*` | 失败残留 | 忽略，只在持锁时清理 |

## 3. 辅助 planner：删除，先迁独立差分

`site/source-inputs/` 构建出的 `site_source_inputs` ELF 与 nmain 的隐藏查询 `__source-inputs`
调用同一个 `compiler-plan` 序列化函数，由同一个 dawnc 编译；两者相等不构成独立证据。它还在消费期使用：
`site/inputs.py` 的 `targets()` 对 14 个包逐个调用它，`bundle` 与 `check-bundle` 都依赖。

在真实项目上比较 JVM 与 native SourcePlan 的唯一检查，是冷 prepare 里「JAR 计划等于 helper 计划」那一句；
仓内其他 `__source-inputs` 用法要么只走 JVM 夹具，要么只比较 native 各阶段。直接删掉 helper 会让这项
独立证据无声消失。所以：

- **K1（随本文交付）** 把它迁到 `scripts/site-dist-diff.sh` 这个显式 JVM oracle：对 selfhost、
  `site/source-inputs`、`site` 与 `packages/` 下每个项目，JVM `bin/dawn __source-inputs` 的输出必须与
  native helper、native `dawnc __source-inputs` 两个 producer 逐字节相等，并与 bundle 回执记录的
  `source_inputs` 相等；两次 native 查询之间输入移动按「输入移动」中止而不是报分歧。
  比较器 `site/source-plan-oracle.py` 每次先跑自测，证明篡改任一侧都会红。
- **K2（已落地）** 删除 `site/source-inputs/` 与 helper ELF，`plan()` 改为
  `dawnc __source-inputs --base ROOT <project>`；oracle 的 producer 由两个减为一个 native 加 JVM。
  冷 prepare 保留一句 JAR 计划等于 dawnc 计划，范围只是回执自己记录的那份 manifest；
  跨全部项目的那份证据在 oracle 里。

合同变化：helper 遇到 Planner 诊断时逐条打印后仍尝试序列化；CLI 的 `run_source_inputs` 直接失败退出，
参数也从 `<repo> <project>` 改为 `--base <repo> <project-dir>`。CLI 更严，site 只会更早拒绝。

## 4. 两套输入口径：一问一尺

| 问题 | 唯一口径 | 不得替代 |
|---|---|---|
| B 是否等于当前树编译闭包的产物 | builder `inputs.compilation`（portable 后的构建闭包，按 `compilation_files` 规则在 `3da2f51d` 复算为 195 个跟踪文件，其中 19 个 `BUILDER_FILES`）| site `source_state(selfhost)`、`plan_sha256`、含 `[java-deps]` 的原始 selfhost manifest |
| 某个 doc 目标或 site 程序的源码是否未变 | site `source_state`：完整 SourcePlan 树逐文件字节，加每个依赖 manifest 旁的 lock 及其缺失 | compilation、`plan_sha256` |

`plan_sha256` 只是清单文本的摘要，不含内容。规则：

1. tool 回执 v3 删去 `source_inputs`、`embedded_std_sha256`、`runtime_inputs_sha256`：它们被
   compilation 的 `source_sha256` 覆盖。`std/CHANGELOG.md` 这类闭包外文件不再使工具失效，这是有意的。
2. compilation 只经 `native_seed.builder.source_files(live=True)` 与 `inputs.compilation` 复算，site 不另写闭包规则。
   为免 `native_seed.inputs` 导入时安装的审计钩子进入 `site/inputs.py` 主进程，封装在 `site/native_tool.py`，以子进程调用。
3. 消费者复算的 compilation 不含 `toolchain_sha256`：B 是哪棵树的编译器不因当前机器的 clang 改变，
   字节可复现性由 prepare 当场负责。现行 v1 不绑定 clang，所以这仍是收紧。
4. tool 回执只出现 `compilation*` 字段，bundle 回执只出现 `source_inputs*` 字段。
5. `site/dawnc.sh` 的 `site_prog_key` 是第三把尺，只决定 site 程序本地缓存；D12-3 只换它的 stamp 来源（K5）。

## 5. 回执 schema 与旧回执失效

| 刀 | tool 回执 | prepared 回执 | bundle 回执 | CI 缓存前缀 |
|---|---|---|---|---|
| D12-3 之前 | `dawn-doc-tool-v1` | `dawn-site-prepared-v1` | `dawn-doc-bundle-v1` | `site-native-v3` |
| K2（已落地） | `dawn-doc-tool-v2`（去 planner 字段，producer 仍 JAR） | 不变 | 不变 | 不变（键值因删除 planner 源而变一次） |
| K3 | `dawn-doc-tool-v3`（native producer） | `dawn-site-prepared-v2` | 不变 | `site-native-v4` |

`dawn-doc-tool-v3` 字段：

| 字段 | 内容 |
|---|---|
| `schema`、`backend`、`producer` | `dawn-doc-tool-v3`、`native`、`native-launcher-generation-copy` |
| `execution` | `development` 与 `development_cc` |
| `source_commit` | 产出时 HEAD，只校验格式，不要求等于当前 HEAD |
| `compilation`、`compilation_sha256`、`compilation_without_toolchain_sha256` | 见 §4 |
| `generation` | `key`、`generation_json_sha256`、`committed_sha256`、`chain_receipt_sha256` |
| `binary` | `tools/<id>/dawnc`、`elf_sha256`、`build_id` |
| `controls` | `native-seed-lock.json` 与 `native-seed-revoked.txt` 原始字节摘要、`native-seed-history/` 文件名与字节清单摘要、`seed_sha256` |
| `recipe` | `site/inputs.py`、`site/native_tool.py`、`site/prepare.sh`、`site/dawnc.sh`、`bin/dawn`、`scripts/native-seed-chain.py`、`scripts/native_seed/launcher.py`、`scripts/fetch_transport_core.py` 的字节记录 |
| `capture_before` | 调 launcher 前的可变输入摘要 |

`recipe` 不再列 `scripts/seedjar.sh`、`seed-release.txt`、`seed-checksums.txt`、`seed-std-checksums.txt`、
`pinned-cc.sh`：它们属于 JAR 链或 CI 编译器选择。`cc-units.sh` 等 `BUILDER_FILES` 已在 compilation 内。
`launcher.py` 与 `native-seed-chain.py` 不在 `BUILDER_FILES`，但决定选链、验证与交付，属于 site 的 producer。

`check_tool` 只接受单一 schema 常量。旧 schema 对消费者是拒绝（提示重跑 prepare），对 prepare 是合法过期；
v1 的 `dawnc.stamp` 不再被任何代码读取；旧 CI 缓存因前缀变化不再恢复。保持不变的保证：`source_state`
对内容、新文件、缺失 lock、symlink 的拒绝，`capture_before` 前后不动，metadata 与 bundle 的全部核对。

## 6. 控制记录：prepare 全验，消费者核原始字节

| 检查项 | prepare 冷 | prepare 热 | `inputs.py check/bundle/check-bundle` | `build.sh` 的子进程 | 单独入口（npm、record.py） |
|---|---|---|---|---|---|
| lock 链全验 | launcher 与 site 各一次 | 是 | 否 | 否 | 经 check，同第三列 |
| lock、history、revoked 原始字节等于回执 | 写入 | 比较或重写 | **是** | 否 | 是 |
| seed 摘要不在撤销集合 | launcher | 是 | 是 | 否 | 是 |
| 工具链探测 | 是 | 是 | 否 | 否 | 否 |
| compilation | 写入 | 完整 | 去工具链部分 | 否 | 是 |
| 副本 ELF 摘要 | 写入 | 摘要加版本与 build ID 探针 | 摘要 | 否，继承 `DAWNC_BIN` | 是 |
| generation 选择 | 仅 miss | 否 | 否 | 否 | 否 |

1. 消费者永不调用 launcher、永不构建；HEAD 变而 compilation 与控制字节不变时沿用副本。
2. 撤销追加任何字节，消费者立即拒绝；prepare 遇到被撤销的 seed 失败，不回退。追加无关摘要只重写 controls。
3. `build.sh` 开头一次 `inputs.py check` 得到 `DAWNC_BIN`，后续 `bundle` 与 `check-bundle` 各一次是现状；
   子进程继承路径不重验。单独入口失败时提示先运行 `site/prepare.sh`。
4. 一次 build 期间新提交的撤销，最迟在生成器运行前的 `check-bundle` 被发现；之后不再复核。
5. prepare 独占 `site/build/.prepare.lock`，`build.sh` 全程以共享模式持同一把锁，prepare 清理旧 tools 目录时不会删掉正在使用的副本。

## 7. 刀序

全部刀不修改 `scripts/native_seed/inputs.py` 声明的 `BUILDER_FILES`，不修改 `selfhost/`、`compiler-plan/`、
`std/`、`runtime/c/`，compilation 身份不变，无需重新资格；`launcher.py`、`native-seed-chain.py`、`bin/dawn`
只被调用或导入。涉及 workflow 的刀同步录 steps lock 并写 Gate-Budget 声明。「先红」指在父提交上
负控必须失败并留存输出；父提交上本来就绿的性质用变异体证明检查会红。

| 刀 | 主题 | 文件 | 必须先红的负控 | CI 墙钟 |
|---|---|---|---|---|
| D0 | 本文 | `docs/site-prepare-native-design.md`、`docs/README.md` | 无 | 无 |
| K0 | 无 Java 执行检测器 | `site/no-java-trace.py`（新），自测挂入 `site/inputs-selftest.py` | 当前 `record.py` 与 `site/build.sh` 被判定执行了 Java；哨兵 `java` 经 PATH、`JAVA_HOME`、多层子进程、绝对路径、改名加 `-jar` 均被抓到；每条检测规则单独关掉后对应正控漏检 | 自测只用哨兵与 `/bin/true` 级命令，秒级以内（待 CI 实测）；全量冷热矩阵不进每推送 CI |
| K1 | SourcePlan 独立差分迁入 site-dist-diff | `scripts/site-dist-diff.sh`、`site/source-plan-oracle.py`（新） | 比较器自测：篡改 JVM 侧、篡改任一 native 侧、篡改 bundle 回执记录、两次 native 查询间输入移动，均非零退出 | 新增约 18 个项目各一次 JVM 查询与两次 native 查询，待实测 |
| K2 | 删除辅助 planner | 删 `site/source-inputs/`；改 `site/inputs.py`（tool v2）、`site/cache-keys.sh`、`site/inputs-selftest.py`、`site/README.md`、[site-native-inputs-design.md](site-native-inputs-design.md) | v1 回执被拒并冷建；包 manifest 写坏时 bundle 失败于 CLI 诊断；planner 夹具删除后其余拒绝项全过 | 冷路径少一次 helper 构建；cache key 变一次 |
| K3 | native producer 与 tool v3 | `site/inputs.py`、`site/native_tool.py`（新）、`site/dawnc.sh`（`site_dawnc` 不再构建，stamp 留到 K5）、`site/build.sh`、`site/inputs-selftest.py`、`scripts/seed-consumers.json`、`.github/workflows/gates.yml`（缓存前缀、种子 commit 获取）与 steps lock | §2.4 与 §6 每一行各一项夹具；闭包内 `.dawn`、`cc-units.sh`、`selfhost/dawn.lock` 改动失效；闭包外文件不失效；`launcher.py` 字节变失效；撤销 seed 拒绝且不回退；override 拒绝；中途输入移动拒绝；并发与被杀 prepare 可恢复；K0 的冷 prepare 格转绿 | 见 §8 |
| K4 | gpu-map harness 去 JVM | `site/gpu-map/record.py`、`site/native-progs.txt`、`site/gpu-map/harness/inputs.txt`、`scripts/seed-consumers.json` | K0 的 `record.py` 与 `build.sh` 格转绿；改动 kernels.dawn 的调用顺序 map 检查仍红 | 去掉每次 build 的一次 JVM 编译与运行；harness 键变动时原生冷建，旧注释记约 40 s |
| K5 | cache key 与单独入口去 JAR stamp | `site/cache-keys.sh`、`site/dawnc.sh`、`site/play-ui/scripts/gen-builtins.mjs`、`site/gpu-map/record.py`、`scripts/seed-consumers.json`、`scripts/seed-consumers-test.py` | `cache-keys.sh` 的 exec 集合只含 shell 工具、`python3`、`git`；无回执时 `npm run build` 失败并提示 prepare；单跑 npm 与 `record.py` 的 K0 格转绿 | 持平或略快 |
| K6 | 文档回填与四格资格 | [site-native-inputs-design.md](site-native-inputs-design.md)、`site/README.md`、[native-seed-cutover-design.md](native-seed-cutover-design.md)、[bootstrap.md](bootstrap.md)、进度回填 | 工具冷热与 metadata 冷热四格、断网（种子预置成功，未预置明确失败）、损坏不回退 | 无 |

依赖：D0 → K0 → K1 → K2 → K3 → K5 → K6；K4 只依赖 K0，与 K3 同改 `site/build.sh` 时串行合并。

K4 的前置是实测 a04933675 之后 C 后端能否编译 harness。**实测能**（2026-12-15，本机）：同一份生成源码
`dawnc build` 退出 0、冷建 56.0 s，运行 0.64 s，标准输出与 `bin/dawn run` 的 JVM 运行逐字节相同。
所以按「能」的那一支恢复 `site_prog` 构建，map 一致性门留在 `build.sh` 内。备用那一支（移到独立 JVM 步骤）
未启用。落地后的实测：`record.py` 冷 52.4 s（含 harness 冷建）、热 0.37 s；被它取代的 JVM 运行热态 4.96 s。

### 7.1 K0 检测器

两层：

- **哨兵层**（随处可用）：临时目录放 `java`、`javac`、`javap`、`jar`、`jshell` 等哨兵，被执行即写标记并以 97 退出；
  PATH 前置该目录，`JAVA_HOME` 指向它，`bin/dawn` 的 JVM 选择因此落到哨兵上。
- **追踪层**（有 `strace` 时）：`strace -f -e trace=execve,execveat` 记录整棵进程树的 exec。规则：
  exec 路径的 basename 是 JDK 启动器；argv 含 `-jar`；exec 路径位于 `JAVA_HOME`、`/jvm/` 或 graalvm 目录下。

GitHub `ubuntu-24.04` 镜像的软件清单（`actions/runner-images` 的 `Ubuntu2404-Readme.md`）不含 `strace`，
本批又不改 workflow，所以每推送 CI 的自测只证明哨兵层与规则函数有效，追踪层控制在缺 `strace` 时明确输出
SKIP 行；有 `strace` 的本机与资格运行必须全部执行。全量冷热矩阵（冷 prepare 需一次 launcher 冷建，
#1003 留存本机冷测 187.9 s）不进每推送 CI。K4 已落地，`gpu-map` 与 `build` 两格已从「已知红」改为硬断言；
K3 落地后冷 prepare 那一格同样改为硬断言（`prepare-cold` 场景），K5 又加入 `cache-keys` 场景。

## 8. CI 墙钟影响

下列失效率是 2026-10-29 至 2026-12-11 的 300 个非合并提交按路径近似统计，不是计时；耗时只引用留存记录，其余标为待测。

| 项 | 数据 | 出处 |
|---|---|---|
| 现行 tool 回执失效率 | 54/300（18%） | 本设计调研统计 |
| compilation 键失效率 | 93/300（31%），其中 51 个提交只因 `scripts/native_seed/` 与控制记录；该期处于 P 切换期，之后预计下降（推断） | 同上 |
| generation 键失效率 | 300/300 | generation 键含 commit |
| launcher 冷建 | 本机 187.936320 s；热启动中位 0.551545 s | #1003（2026-11-26，`CC_JOBS=1`） |
| 现行 JAR 冷建 dawnc | 约 35 s | `site/build.sh` 注释 |
| site 作业声明 | claim 380 s；P99 364 s、中位 210 s，46 个样本 | `gates.yml` site 作业注释（2026-11-25 重述） |

K3 的估计：命中时 prepare 由 JAR 热检查换成 native 热检查，变化在秒级（待测）；miss 时单次增加约 155 至 270 s
（runner 冷建耗时待测，按本机值的 1.0 至 1.6 倍估），miss 频率由约 18% 升到约 31%。miss 样本将主导 P99，
按现行公式粗估 claim 需要约 545 至 665 s，仍低于 950 s 的杆，但须写 Gate-Budget 并在观测窗口后重述。
K1 新增的 JVM 查询待实测后写入其 PR。

## 9. 外部工程类比

| 工程 | 机制 | 对本文的支持 |
|---|---|---|
| [Bazel 远程缓存](https://bazel.build/remote/caching) | action key 是命令、参数、环境与输入摘要的哈希；action cache 与 CAS 分开 | §2.2：以输入内容为键复用产物，与产出它的提交无关 |
| [Go 构建缓存](https://pkg.go.dev/cmd/go/internal/cache) | ActionID 哈希命令行、环境、输入内容与可执行文件内容；找到条目不保证文件仍在 | 键含执行者自身（`BUILDER_FILES`、recipe）；条目存在不等于产物完好，对应 §2.4 |
| [Nix 内容寻址输出](https://nix.dev/manual/nix/2.28/store/derivation/outputs/content-address) | 输入寻址随任何上游变化；内容寻址支持 early cutoff | 方案 A 把 commit 纳入键，等于放弃 cutoff |
| [Nix GC 根](https://nix.dev/manual/nix/2.34/package-management/garbage-collector-roots) | 引用存储路径需要显式根，删除 `result` 后根悬空 | 选副本：launcher 没有根协议 |
| [Rust bootstrap](https://blog.rust-lang.org/inside-rust/2025/05/29/redesigning-the-initial-bootstrap-sequence) `download-rustc = "if-unchanged"`（[#83368](https://github.com/rust-lang/rust/pull/83368)） | 编译器目录未变时复用 CI 构建的 rustc，有改动则本地构建，并有测试保证有改动时不误用 | 跨提交复用 B 的先例；对应 K3「改闭包内文件必须失效」 |
| [Cargo fingerprint](https://doc.rust-lang.org/beta/nightly-rustc/cargo/compiler/fingerprint/index.html) | 编译失败不更新 fingerprint | §2.3：回执最后写，失败 staging 不参与选择 |
| [TUF 规范](https://theupdateframework.io/specification) | 客户端识别冻结与回滚，timestamp/snapshot 限定重放窗口 | §6：低成本新鲜度检查在消费者，完整验证集中在 prepare；只借其分层，不声称撤销流程同构 |

## 10. 不做的（理由）

1. **不直接引用 launcher generation**：键含 commit，文档提交也冷建；路径不在 site 缓存内；没有根协议。
2. **不另写无缓存 builder 调用**：重复 launcher 的锁、staging、种子与损坏分类，并发时双倍冷建。
3. **不改 `BUILDER_FILES`、launcher 或选链**：包括不给 `native-seed-chain.py` 加子命令、不放宽 `jobs == 1`；
   改动会改变 compilation 身份或选链合同，D12-3 就变成需要重新资格的 builder 改动。
4. **不让消费者调用 `builder.verify_receipt`**：它要求 `source_commit == HEAD`，跨提交复用时必然失败。
5. **不支持用 `DAWN_NATIVE_SEED*` override 产出 site 回执**：回执须由仓内控制记录复现。
6. **不在 D12-3 内建每推送共享 B 的独立 CI 作业**：它能把 miss 成本移出 site 作业的关键路径，但牵涉 workflow
   形态、artifact 身份与 `needs:` 依赖，另立研究。
7. **不删 site-dist-diff 的 JVM 腿与 Java metadata 的 javac/反射 oracle**：它们是显式独立证据，D12-3 去的是
   生产 prepare 的执行依赖。
8. **不改 Java metadata 的数据来源**：冷数据仍从锁定 JDK 字节提取，无 JVM 执行。
9. **不重写 `site_prog_key` 的依赖遍历**：只换 stamp 来源，统一到 SourcePlan 是另一个主题。
10. **不自动修复损坏的 site 缓存**：与 launcher 合同一致，显式清理后冷建。
11. **K0 不把 `strace` 装进每推送 CI**：本批不改 workflow 形态；追踪层由本机与资格运行承担，CI 守住哨兵层与规则函数。

## 11. 落地记录与资格实测（K3、K5、K6）

交付为同一个 PR 的三个提交：K3 native producer 与 tool v3，K5 cache key 与单独入口去 JAR stamp，
K6 本节与文档回填。提交哈希以合并后的 main 为准（rebase 合并会重写哈希）。本批不改 `BUILDER_FILES`、
`selfhost/`、`compiler-plan/`、`std/`、`runtime/c/`、`launcher.py`、`native-seed-chain.py`、`bin/dawn`，
compilation 身份不变，无需重新资格。

### 11.1 与 §5、§6 的差异和实现中钉死的细节

1. `recipe` 字段存的是各文件 `path`、`size`、`sha256` 的记录列表（不是单个摘要），`capture_before` 另含这份记录的摘要。
2. 回执必须是规范 JSON（排序键、紧凑分隔、末尾换行），字段集合必须与 §5 完全相同，多一个或少一个都算损坏。
3. 控制记录之外的任何过期都冷建，包括 `recipe` 变化与 `development_cc` 变化；只有控制记录变化而 compilation、recipe、
   `development_cc` 都不变时，prepare 先用 `probe-binary` 核副本字节与 build ID，再原地重写回执的 `controls`，不冷建。
4. `tools/` 下只允许内容键目录，每个目录恰好四个常规文件（`dawnc`、`chain-receipt.json`、`generation.json`、
   `committed.json`），出现多余、缺失、符号链接或字节变化都是损坏，错误信息附带唯一的修复步骤：删除
   `site/build/native/tools` 与 `site/build/native/dawnc.tool.json` 后重跑 prepare。损坏永不回退 JAR。
5. 失败的冷建 staging 目录保留供诊断，不参与选择，下一次持锁的 prepare 清扫。
6. native 的 `contract.canonical` 在 JSON 字节末尾追加换行，回执里的 `compilation_sha256` 与
   `compilation_without_toolchain_sha256` 取自这份字节。验证时重算必须用同一口径（`inputs.native_identity`）。
   第一次真实冷 prepare 就是因为这里用了不带换行的口径而在最后一步失败，自测用同一个错误口径造夹具所以没有发现；
   修复后夹具改用 native 口径，并留下首次失败的日志作为证据。
7. `scripts/seed-consumers-test.py` 里关于 `site_dawnc_stamp` 的旧探针不再成立：K5 之后它不调用 `bin/dawn`，改为在真实树上证明
   `DAWN_SEED_CHAIN=jar` 与 PATH 上冒充 launcher 的程序都不改变 stamp。
8. CI：`site` 作业的 checkout 改为完整历史（冷建要配对种子的历史提交，与 `native-seed-push` 同因），
   缓存前缀 `site-native-v3` 改 `v4`，作业 claim 由 380 s 提到 665 s（`push-total` 41020 s 改 41305 s，
   提交正文带 `Gate-Budget` 声明）。步骤文本没有变化，steps lock 无需重录。

### 11.2 K3 与 K5 的先红与转绿

| 项 | 验证 | 结果 |
|---|---|---|
| 回执夹具 | `inputs-selftest.py` 36 项控制，每项断言拒绝的类别，以及 prepare 是否走到冷路径 | 全部通过 |
| 过期与损坏分开 | 5 项过期（无回执、旧 schema、未知 schema、闭包移动、recipe 移动）断言走到冷路径；14 项损坏（缺字段、多字段、非 JSON、重复键、非规范、`capture_before` 不符、controls 与 seed 不符、驱动被换、不可执行、多文件、缺文件、符号链接、文件被改、tools 下多余条目）断言不冷建 | 通过 |
| 控制记录单独过期 | 夹具断言 prepare 不冷建，`compilation` 与 `binary` 不变，只重写 `controls` | 通过 |
| 并发 | 独占持锁者持 5 s，等待者在其释放的同一毫秒取得；共享锁等待者同样在独占释放时取得 | `site/build/.prepare.lock` 独占与共享均互斥 |
| 被杀 prepare 的遗留 | 手工构造 `.tool-staging-*` 遗留，再跑 prepare | 被清扫，回执仍通过 |
| K0 冷 prepare 格 | 父提交上 `prepare-cold` 场景记为已知红 | 改为硬断言，真实 `strace -f` 下 0 Java |
| K5 stamp | 恢复旧 stamp 后新探针失败（stamp 不是裸摘要），`cache-keys.sh` 881 次 execve | 新 stamp 下探针通过，221 次 execve，涉及的程序只有 awk、bash、cut、dirname、find、git、grep、python3、sha256sum、sort、xargs |
| 单独入口 | 无回执时 `npm run build` 以非零退出并提示 `run site/prepare.sh first` | 有回执时 `npm run gen-builtins` 14 次 exec、`record.py` 28 次 exec，均 0 Java |

没有留下专门夹具的两项如实记录：冷建期间输入移动由 launcher 自身的 live 重扫拒绝（早期实现的一次冷建中被意外触发，
报 `source changed during build; native launch refused, no fallback to jar`），新实现在冷建后还会复查
`capture_before`，但这一复查没有单独夹具；revoked seed 与 `DAWN_SEED`、`DAWN_NATIVE_SEED*` 覆盖的拒绝
在早期实现上实测过，新实现的 `capture --full` 与 `build-tool` 保留了同样的检查，本批最终树上未重放。

### 11.3 四格资格（本机，真实 `strace -f -e trace=execve,execveat`，全部 0 Java）

| 工具 | metadata | 墙钟 | exec 数 | 说明 |
|---|---|---|---|---|
| 冷（launcher 与 site 副本都冷） | 热 | 7 分 19.7 秒（首次 7 分 4.7 秒，因摘要缺陷失败于最后一步） | 1041 | 峰值驻留 1.08 GB |
| 热 | 热 | 41.95 秒（追踪下），2.3 秒（不追踪） | 134 | `check` 0.59 s，`capture` 0.43 s，`capture --full` 1.40 s |
| 热 | 冷 | 42.3 秒（追踪下） | 134 | 提取结果与此前逐字节相同 |
| 冷（launcher generation 已热，只重做 site 副本） | 冷 | 83.1 秒（追踪下） | 380 | 提取结果与此前逐字节相同 |

追踪的开销很大：同一热路径不追踪 2.3 秒、追踪 42 秒，所以追踪下的墙钟只用于对比格与格，不能当作 CI 耗时。
冷格 7 分 19.7 秒也含追踪开销，#1003 的不追踪本机冷测是 187.9 s；CI runner 上的真实 miss 成本仍待观测，
§8 的 665 s 仍是计划值。

断网（`unshare -rn`，网络不可达）：

| 情形 | 结果 |
|---|---|
| `.dawn/native-seeds` 已预置，launcher 缓存被移走（真冷建） | 成功，462.1 秒，1059 次 exec，0 Java，generation key 与联网时相同 |
| 未预置 | 35 秒内以 `seed-fetch: cannot download the locked seed ... no fallback to jar` 失败，没有 Java，也没有改用旁边的 JAR 种子 |

损坏不回退（真实运行）：驱动追加一个字节、工具目录多一个文件、回执被截断，三种都以非零退出并给出唯一修复步骤，
驱动仍保持损坏（没有被重建覆盖），没有 Java 执行；按提示清理后恢复。

五个场景在最终树上全部通过：`prepare-hot` 134 次 exec、`prepare-cold` 380 次（launcher 已热）、`gpu-map` 28 次、
`cache-keys` 96 次、`build` 1698 次，`selftest` 46 项控制。原始输出留在交付报告的证据目录。

### 11.4 D12-4a 站点部署链零 Java 收口

D12-3 将 `site/prepare.sh`、`site/build.sh` 与独立前端/脚本入口切至零 Java 后，`site/redeploy.sh` 内仍遗留一条未清理的 `export DAWN_SEED_CHAIN=jar` 与对应的 `scripts/seed-consumers.json` 登记项。D12-4a 完成最后一公里收口：

1. 删除 `site/redeploy.sh` 的 `export DAWN_SEED_CHAIN=jar` 与 `scripts/seed-consumers.json` 对应条目（显式 JAR 消费者登记由 170 项降至 169 项）。
2. 在 `CLAUDE.md`、`docs/bootstrap.md`、`docs/native-seed-cutover-design.md` 与 `playground/deploy/DEPLOY.md` 中明确站点部署前置为 `./site/prepare.sh`（native），`site/redeploy.sh` 不再携带 `DAWN_SEED_CHAIN=jar`；`playground/deploy/redeploy.sh` 保留 `DAWN_SEED_CHAIN=jar`。
3. 在 `scripts/deploy-guards/run.sh` 新增 `c_s_no_java_chain` 与 `c_s_no_java_exec`（含回退注入 `export DAWN_SEED_CHAIN=jar` 与调用 `java` 哨兵两个必红变异体），并在 `site/no-java-trace.py` 的 `selftest` 与新增 `redeploy` 场景中以哨兵加 `strace` 守护部署脚本的零 Java 与零 JAR 选链边界。
